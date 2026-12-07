# Notes — Community Library assignment

**Candidate:** Abhayrajj B

**Live links**
- Supabase project URL: `https://yairmsylxkzqrfkzyxht.supabase.co`
- Anon (publishable) key: `sb_publishable_E-24csBVrcr9tceU73RbQQ_fHgUigvO`
- Edge Function: `https://yairmsylxkzqrfkzyxht.supabase.co/functions/v1/popular-books` (plain GET, no auth header needed)

**Files:** `migration.sql` (fixed Part 1) · `migration_002.sql` (reservations) · `supabase/functions/popular-books/index.ts` · `index.html` · `screenshots/`

I used AI (Claude) as a pair programmer, as the brief allows. I checked every fix myself by running the SQL and calling the API as an anonymous visitor.

---

## 1. Problems found in Part 1

Each fix is marked `FIX #n` in `migration.sql`. Apart from that, the file is unchanged and the verification block is untouched.

**FIX #1: tables created in the wrong order.**
`loans` was created before `books`, but `loans.book_id` references `books(id)`. Once I fixed #2, the run stopped with `relation "books" does not exist`. I moved the BOOKS section above LOANS.

**FIX #2: typo in a column name.**
The first run failed with `column "rating" does not exist`. The column was declared as `ratng`, but the CHECK constraint uses `rating`. I renamed the column to `rating`.
(Postgres reports this error before the missing-table error, which is why I hit #2 before #1.)

**FIX #3: the public catalogue was invisible, with no error.**
After #1 and #2 the file ran and all three lines printed PASS. Then I queried the books table the way the website does, through the REST API with the anon key:

```
GET /rest/v1/books   ->   200 OK   []
```

An empty list, with no error. The comment in the file says "any visitor should be able to browse every book". The cause: `alter table books enable row level security` was there, but no policy was ever created for `books`. With RLS on and no policy, Postgres hides every row. The verification block didn't catch it because the SQL Editor runs as a superuser, and superusers skip RLS. It counted 8 books and printed PASS.
Fix: I added a read-only policy, `books_public_read` (`for select to anon, authenticated using (true)`), plus an explicit `grant select`. Afterwards the anon call returns all 8 books. I also confirmed that `members` and `loans` still return `[]` to the public, which is correct because they are private.

## 2. Hardest to spot

FIX #3, because nothing tells you it is broken. You get no error, the HTTP status is 200 and the checks say PASS. The bug only shows when you behave like a real visitor and notice the data is missing. Bugs #1 and #2 announce themselves. This one looks exactly like "the library has no books". The lesson for me: testing from the SQL Editor proves very little about RLS, because the editor bypasses it.

## 3. Reservations design (`migration_002.sql`)

- **Columns:** `member_id` and `book_id` (foreign keys, `on delete cascade` like `loans`), `status`, `reserved_at`, `notified_at`, `closed_at`.
- **Status instead of deleting rows:** `waiting → notified → fulfilled`, or `cancelled`. Old reservations stay as history, like loans do. CHECK constraints keep the timestamps consistent with the status.
- **No double reservations:** a *partial* unique index on `(member_id, book_id) WHERE status IN ('waiting','notified')`. A plain unique constraint would block the member from ever reserving that book again, even years later. The partial index only blocks a second *open* reservation.
- **Only books that are out can be reserved:** a trigger refuses the insert if fewer loans are open than `copies_total` (a copy is on the shelf, so borrow it instead). It also refuses a member reserving a book they already have. This is enforced in the database, so no app can skip it.
- **Notification:** when a loan's `returned_on` changes from empty to a date, a trigger moves the oldest waiting reservation for that book to `notified` and sets `notified_at`. That gives one returned copy to one person, first come first served. The row is the notification: an email job or a Realtime subscription can pick it up. Sending the actual email is outside the database and I didn't build it.
- **Security definer triggers:** under RLS a member can only see their own loans. A normal trigger would count only those and wrongly decide a copy is free, so the trigger functions run as the owner with a pinned `search_path`.
- **RLS:** consistent with `loans`. Reservations are private. The public gets nothing, and a signed-in member can read only their own and create only their own (in `waiting` status). Status changes go through the triggers or library staff (service role).
- **Verification:** 7 lines in the same PASS/FAIL style. They test the real rules: shelf book refused, loaned-out book allowed, duplicate blocked, return notifies, re-reserve after closing, anon blocked. The test data is rolled back, so the Part 1 counts stay at 8.

## 4. Not finished / limitations

- **Members aren't linked to login accounts.** The policies compare `auth.uid()` with `members.id`, but `members.id` is a random UUID, not the id of a Supabase Auth user. In practice no signed-in user would ever match their own row. I kept the original model, since rewriting it was out of scope, and followed the same pattern for reservations. The proper fix is a `user_id uuid references auth.users` column on `members`, with policies that check it.
- **No email or push notification.** The database records the notification (`status='notified'`), but nothing sends it yet.
- **The Edge Function counts loans in code**, after reading all of them with the service role key. That is fine for 8 loans, but a real library should use a SQL view or function that does `GROUP BY` and returns only the top 3. Ties (White Tiger and Train to Pakistan both have 2) are broken alphabetically so the order is stable.
- **No cancel policy:** members cannot cancel their own reservation through the API yet. Only staff can.
- **Where I got stuck on deployment:** my first CLI access tokens came from a different Supabase account than the one that owns this project, so `functions deploy` kept returning 403. Once I generated a token from the correct account, it deployed first time. The function is deployed with JWT verification off, so a plain GET works without any headers.

**Live checks I ran after deploying** (as a visitor, with the publishable key only):
- `GET /rest/v1/books` → 8 books · `/loans` → `[]` · `/members` → `[]` · `/reservations` → permission denied
- `GET /functions/v1/popular-books` → 200, The Guide (3), The White Tiger (2), Train to Pakistan (2)
- `POST` to the function → 405 with a JSON error (no crash)
