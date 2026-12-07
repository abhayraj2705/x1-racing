-- ============================================================================
-- COMMUNITY LIBRARY — MIGRATION 002: RESERVATIONS
-- Part 2 of the assignment. Run AFTER migration.sql.
--
-- Feature: a member can reserve a book that is currently out on loan (no
-- copy on the shelf), and is notified when a copy comes back.
--
-- Rules enforced by the database (not by the app):
--   * A reservation belongs to one member and one book (foreign keys).
--   * You can only reserve a book when every copy is out on loan.
--   * You cannot reserve a book you yourself currently have on loan.
--   * One member cannot hold two OPEN reservations for the same book.
--     (Once a reservation is fulfilled or cancelled they may reserve again.)
--   * When a copy is returned, the longest-waiting reservation for that book
--     is moved to 'notified' and stamped with notified_at. That row is the
--     notification: an app, email job or Realtime subscription reads it.
--   * Row level security matches loans: private, a member sees only their own.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 1. TABLE
-- ----------------------------------------------------------------------------

create table reservations (
  id            uuid primary key default gen_random_uuid(),
  member_id     uuid not null references members(id) on delete cascade,
  book_id       uuid not null references books(id)   on delete cascade,
  status        text not null default 'waiting'
                check (status in ('waiting', 'notified', 'fulfilled', 'cancelled')),
  reserved_at   timestamptz not null default now(),
  notified_at   timestamptz,
  closed_at     timestamptz,

  -- Timestamps must agree with the status, so the row can't lie about itself.
  constraint reservations_notified_has_time
    check (status <> 'notified' or notified_at is not null),
  constraint reservations_closed_has_time
    check ((status in ('fulfilled', 'cancelled')) = (closed_at is not null))
);

comment on table reservations is
  'A member''s place in the queue for a book that is fully out on loan. '
  'Open = waiting or notified. Closed = fulfilled or cancelled.';


-- ----------------------------------------------------------------------------
-- 2. INDEXES
-- ----------------------------------------------------------------------------

-- The core rule: at most ONE open reservation per (member, book).
-- A partial unique index (rather than a plain unique constraint) still lets
-- the member reserve the same book again later, after the old one is closed.
create unique index uq_reservations_one_open_per_member_book
  on reservations (member_id, book_id)
  where status in ('waiting', 'notified');

-- Fast lookup of the queue for a book, oldest first.
create index idx_reservations_book_queue
  on reservations (book_id, reserved_at)
  where status = 'waiting';

create index idx_reservations_member on reservations (member_id);


-- ----------------------------------------------------------------------------
-- 3. RULE: only reserve a book that is out on loan
--
--    SECURITY DEFINER because the check must count ALL open loans for the
--    book. Under RLS a member can only see their own loans, so a normal
--    (invoker) trigger would undercount and let reservations through.
--    search_path is pinned so the definer function can't be hijacked.
-- ----------------------------------------------------------------------------

create or replace function reservations_check_book_unavailable()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_copies   int;
  v_on_loan  int;
begin
  select copies_total into v_copies from books where id = new.book_id;

  select count(*) into v_on_loan
    from loans
   where book_id = new.book_id
     and returned_on is null;

  if v_on_loan < v_copies then
    raise exception 'Book % has a copy on the shelf (% of % on loan); borrow it instead of reserving',
      new.book_id, v_on_loan, v_copies
      using errcode = 'check_violation';
  end if;

  if exists (select 1 from loans
              where book_id = new.book_id
                and member_id = new.member_id
                and returned_on is null) then
    raise exception 'Member % already has book % on loan', new.member_id, new.book_id
      using errcode = 'check_violation';
  end if;

  return new;
end;
$$;

create trigger trg_reservations_check_book_unavailable
  before insert on reservations
  for each row execute function reservations_check_book_unavailable();


-- ----------------------------------------------------------------------------
-- 4. RULE: notify the next person in the queue when a copy is returned
--
--    Fires when a loan's returned_on goes from NULL to a date. The oldest
--    'waiting' reservation for that book becomes 'notified'. One returned
--    copy notifies exactly one person (first come, first served).
-- ----------------------------------------------------------------------------

create or replace function loans_notify_next_reservation()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update reservations
     set status = 'notified',
         notified_at = now()
   where id = (
           select id
             from reservations
            where book_id = new.book_id
              and status = 'waiting'
            order by reserved_at, id
            limit 1
            for update skip locked
         );
  return new;
end;
$$;

create trigger trg_loans_notify_next_reservation
  after update of returned_on on loans
  for each row
  when (old.returned_on is null and new.returned_on is not null)
  execute function loans_notify_next_reservation();

-- These trigger functions are not meant to be called directly via the API.
revoke execute on function reservations_check_book_unavailable() from public, anon, authenticated;
revoke execute on function loans_notify_next_reservation()       from public, anon, authenticated;


-- ----------------------------------------------------------------------------
-- 5. ROW LEVEL SECURITY
--
--    Same model as loans in migration.sql: reservations are private member
--    data. Never readable by the public (anon). A signed-in member can see
--    and create only their own. Status changes (notify / fulfil / cancel)
--    happen through the triggers above or by library staff using the
--    service role, which bypasses RLS.
-- ----------------------------------------------------------------------------

alter table reservations enable row level security;

create policy reservations_own_rows on reservations
  for select
  to authenticated
  using (auth.uid() = member_id);

create policy reservations_insert_own on reservations
  for insert
  to authenticated
  with check (auth.uid() = member_id and status = 'waiting');

revoke all on reservations from anon;
grant select, insert on reservations to authenticated;


-- ----------------------------------------------------------------------------
-- 6. VERIFICATION
--    Same style as migration.sql. All lines must read PASS.
--    The behaviour tests run inside a block that is rolled back at the end,
--    so no test data is left behind (books stay 8, loans stay 8).
-- ----------------------------------------------------------------------------

do $$
declare
  v_ok         boolean;
  v_shelf      boolean := false;  -- reserving an available book is refused
  v_reserve    boolean := false;  -- reserving a fully-loaned book works
  v_dup        boolean := false;  -- second open reservation is refused
  v_notify     boolean := false;  -- returning the copy notifies the reserver
  v_again      boolean := false;  -- can reserve again once the old one is closed
  v_anon       boolean := false;  -- public (anon) cannot see reservations
  v_asha uuid; v_ravi uuid; v_book uuid; v_loan uuid; v_res uuid;
  v_status text;
  v_count int;
begin
  select count(*) = 1 into v_ok
    from information_schema.tables
   where table_schema = 'public' and table_name = 'reservations';
  raise notice '[1/7] reservations table created ......... %', case when v_ok then 'PASS' else 'FAIL' end;

  begin
    select id into v_asha from members where email = 'asha@example.com';
    select id into v_ravi from members where email = 'ravi@example.com';
    -- 'Em and the Big Hoom' has 1 copy and no loans in the seed data.
    select id into v_book from books   where title = 'Em and the Big Hoom';

    -- (a) copy is on the shelf -> reservation must be refused
    begin
      insert into reservations (member_id, book_id) values (v_ravi, v_book);
    exception when check_violation then
      v_shelf := true;
    end;

    -- (b) Asha borrows the only copy -> now Ravi can reserve it
    insert into loans (member_id, book_id) values (v_asha, v_book) returning id into v_loan;
    insert into reservations (member_id, book_id) values (v_ravi, v_book) returning id into v_res;
    v_reserve := v_res is not null;

    -- (c) Ravi tries to reserve the same book again while still open
    begin
      insert into reservations (member_id, book_id) values (v_ravi, v_book);
    exception when unique_violation then
      v_dup := true;
    end;

    -- (d) Asha returns the book -> Ravi's reservation becomes 'notified'
    update loans set returned_on = current_date where id = v_loan;
    select status into v_status from reservations where id = v_res;
    v_notify := v_status = 'notified'
                and (select notified_at is not null from reservations where id = v_res);

    -- (e) Ravi collects it (fulfilled) -> he may reserve the book again later
    update reservations set status = 'fulfilled', closed_at = now() where id = v_res;
    insert into loans (member_id, book_id) values (v_asha, v_book);
    begin
      insert into reservations (member_id, book_id) values (v_ravi, v_book);
      v_again := true;
    exception when others then
      v_again := false;
    end;

    -- (f) the public website (anon role) must see zero reservations
    set local role anon;
    begin
      select count(*) into v_count from reservations;
      v_anon := v_count = 0;
    exception when insufficient_privilege then
      v_anon := true;  -- no access at all is also correct
    end;
    reset role;

    -- throw everything above away
    raise exception using errcode = 'P0001', message = 'rollback_verification_data';
  exception when sqlstate 'P0001' then
    if sqlerrm <> 'rollback_verification_data' then raise; end if;
  end;

  raise notice '[2/7] cannot reserve a book on the shelf .. %', case when v_shelf   then 'PASS' else 'FAIL' end;
  raise notice '[3/7] can reserve a book out on loan ...... %', case when v_reserve then 'PASS' else 'FAIL' end;
  raise notice '[4/7] duplicate open reservation blocked .. %', case when v_dup     then 'PASS' else 'FAIL' end;
  raise notice '[5/7] return notifies next in queue ....... %', case when v_notify  then 'PASS' else 'FAIL' end;
  raise notice '[6/7] can reserve again after closing ..... %', case when v_again   then 'PASS' else 'FAIL' end;
  raise notice '[7/7] public cannot read reservations ..... %', case when v_anon    then 'PASS' else 'FAIL' end;
end$$;

-- END MIGRATION 002
