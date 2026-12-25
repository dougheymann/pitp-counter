# Potluck in the Park guest counter

A one-button guest counter for Christmas Dinner, plus a live dashboard. Volunteers at seven posts (A to E) tap once for each guest who passes; the dashboard turns the counts into how many guests are waiting outside, queuing on the mezzanine, dining and in the building.

- `index.html`: counter page for volunteers (PIN, name, pick a post, tap)
- `dashboard.html`: live counts, refreshed every 15 seconds, with a CSV download
- `signs.html`: printable QR sign for each post; the code opens the counter with that post chosen
- `sql/setup.sql`: creates the database tables and functions in Supabase
- `sql/test-data.sql`: loads a simulated afternoon for checking the dashboard
- `sql/reset.sql`: clears all taps and shifts before the real event

Static pages on GitHub Pages; data in Supabase (Free plan). No build step.

## One-time setup

1. **Database.** Supabase dashboard > SQL Editor > New query. Paste all of `sql/setup.sql`, replace `CHANGE-ME` on the last line with the event PIN (6+ characters), and click Run.
2. **Hosting.** GitHub repo > Settings > Pages > Build and deployment > Source: Deploy from a branch; Branch: `main`, folder `/ (root)`; Save. The site appears at `https://dougheymann.github.io/pitp-counter/` within a few minutes.
3. **Custom domain (optional).** Add a DNS record `CNAME counter -> dougheymann.github.io`, then enter `counter.heymann.co` under Settings > Pages > Custom domain and tick Enforce HTTPS once it's offered.

## Before the event

- To check the dashboard with realistic numbers, run `sql/test-data.sql`; run `sql/reset.sql` afterwards.
- Run `sql/reset.sql` once more on the morning of the event so only real taps count.
- Open `signs.html` and print the seven signs.

## How it works

- Each phone saves every tap on the device first, then sends it to Supabase within a couple of seconds, or as soon as signal returns. A tap id made on the phone means a resend never counts twice.
- One volunteer holds a post at a time. Picking a held post asks before taking it over; the old phone is told and its later taps are dropped.
- The pages are public files, but every database function checks the event PIN, and the tables are in a private schema the API can't reach. The publishable key in `config.js` is meant to be public.
- To change the PIN, run `select pitp.set_pin('new-pin');` in the SQL Editor. Phones will ask for the new PIN; taps saved on them send once it's entered.

## Dashboard formulas

| Number | Formula |
| --- | --- |
| Tickets distributed | A |
| Waiting outside | A − B |
| Queuing on mezzanine | B − (C1 + C2) |
| Meals served | C1 + C2 |
| Dining | (C1 + C2) − (D1 + D2) |
| In the building | B − E |

Posts B1, B2 (right and left mezzanine halls) and F (gifts) were retired on Dec 25 in favour of a single post B; see `sql/update-2026-12-25-single-b.sql`.

QR codes are drawn with [qrcode-generator](https://github.com/kazuhikoarase/qrcode-generator) (MIT), bundled in `vendor/`.
