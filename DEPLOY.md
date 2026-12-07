# Deploy checklist (for you, don't include in the zip)

Everything is written and tested locally. These steps need YOUR Supabase account.

## 1. Create the project (~3 min)
supabase.com → sign in → **New project** → any name, region *Mumbai*, save the DB password.
When it's ready: **Project Settings → API** → copy the **Project URL** and the **anon / publishable key**.
(Never copy the service_role / secret key anywhere.)

## 2. Run Part 1 (~2 min)
**SQL Editor → New query** → paste all of `migration.sql` → **Run** → screenshot the 3 PASS lines.

If the editor doesn't show the NOTICE lines, run it with psql (it's installed), which prints them.
Use **Connect → Session pooler** connection string from the dashboard:
```
psql "postgresql://postgres.REF:PASSWORD@aws-0-ap-south-1.pooler.supabase.com:5432/postgres" -f migration.sql
```
If a previous attempt half-ran and you get "already exists", run this first:
`drop table if exists reservations, loans, books, members cascade;`

## 3. Run Part 2
Same thing with `migration_002.sql` → screenshot the 7 PASS lines.

## 4. Prove the silent bug is fixed, as a visitor (PowerShell)
```
$U="https://REF.supabase.co"; $K="YOUR-ANON-KEY"
curl.exe -s "$U/rest/v1/books?select=title" -H "apikey: $K"     # 8 books
curl.exe -s "$U/rest/v1/loans?select=*"     -H "apikey: $K"     # []  (private)
curl.exe -s "$U/rest/v1/members?select=*"   -H "apikey: $K"     # []  (private)
```

## 5. Deploy the Edge Function (from this folder)
```
npx supabase@latest login
npx supabase@latest functions deploy popular-books --project-ref REF --no-verify-jwt --use-api
curl.exe -s https://REF.supabase.co/functions/v1/popular-books
```
Expect The Guide (3), The White Tiger (2), Train to Pakistan (2).
`--no-verify-jwt` matters: without it the reviewers' plain GET gets 401.

## 6. The page
Edit the two constants at the top of `index.html` → double-click it → screenshot both sections filled.

## 7. Finish
- Fill the "Live links" block at the top of `NOTES.md`, edit section 4.
- Put screenshots in `screenshots/`.
- Zip and email to jobs@X1Racing.in, **subject = your full name**, before 8:00 PM:
```
Compress-Archive -Path migration.sql,migration_002.sql,index.html,NOTES.md,supabase,screenshots -DestinationPath submission.zip -Force
```
