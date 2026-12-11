# Kapra Silai backend setup (free, about 10 minutes)

The app now talks to a free Supabase database. Until it is connected, the app
keeps running in its old offline demo mode, so nothing breaks before setup.

## 1. Create the Supabase project

1. Go to <https://supabase.com>, sign in with Google, and click **New project**.
2. Name: `kapra-silai`. Region: **Singapore** or **Mumbai** (closest to Pakistan).
3. Choose a strong database password and keep it somewhere safe. Plan: **Free**.

## 2. Turn on the timer (pg_cron)

**Database → Extensions** → search `pg_cron` → enable it.
This runs the automation every 5 minutes: accept timeouts, reassigning orders,
late-order credits, reminders, pausing tailors and releasing payouts.

## 3. Create the tables and rules

**SQL Editor → New query** → paste all of
[`supabase/migrations/001_kapra_backend.sql`](supabase/migrations/001_kapra_backend.sql) → **Run**.
It is safe to run again later.

## 4. Login settings (no SMS cost)

People log in with **phone number + password**. The app turns the phone number
into a private login email (`p923001234567@users.kaprasilai.pk`), so no SMS or
email is ever sent.

**Authentication → Sign In / Providers → Email**: keep Email enabled and turn
**Confirm email OFF**. Save.

## 5. Connect the app

**Project Settings → API**: copy the **Project URL** and the **anon public** key.
Either send them to Claude in the project thread, or put them at the top of
[`kapra-cloud.js`](kapra-cloud.js):

```js
var SUPABASE_URL = 'https://xxxx.supabase.co';
var SUPABASE_ANON_KEY = 'eyJ...';
```

The anon key is meant to be public. All protection is done by the database rules.

To test on one phone before publishing, open the app's **Cloud Backend**
settings box and paste the same URL and key there.

## 6. Make yourself admin and set your payment number

1. Sign up in the app with your own phone number.
2. In **SQL Editor**, run (with your number, starting 92):

```sql
update public.profiles set role = 'admin'
where id = (select id from auth.users where email = 'p923001234567@users.kaprasilai.pk');

update public.app_settings set text_value = '0300 1234567' where key = 'platform_wallet';
```

The **My Account** button in the app now shows an **Admin** tab with the money
summary, today's payout list, commission payments to confirm, customer problems
and paused tailors.

## 7. Keep it awake (free)

Supabase pauses free projects after 7 days without use. A GitHub Action pings
it once a day. In GitHub: **Settings → Secrets and variables → Actions →
Variables → New repository variable**:

- `SUPABASE_URL` = your Project URL
- `SUPABASE_ANON_KEY` = your anon key

## Changing the rules

Every number is in the `app_settings` table (**Table Editor → app_settings**).
Change the value and it applies at once. No code change is needed. Defaults:

| Setting | Default | Meaning |
|---|---|---|
| default_commission_rate | 0.15 | 15% of the stitching price |
| founding_rate / founding_slots / founding_until | 0.10 / 30 / 20270228 | First 30 tailors pay 10% until 28 Feb 2027 |
| referral_tailor_rate / referral_tailor_orders | 0.05 / 10 | A tailor who brings another tailor pays 5% on 10 orders |
| booking_fee | 99 | PKR added to each order for the platform |
| require_prepay | 1 | 1 = pay upfront by JazzCash/EasyPaisa + transaction ID; 0 = cash on delivery allowed |
| min_city_tailors | 5 | A city takes bookings only with this many active tailors |
| accept_minutes | 15 | Time a tailor has to accept |
| broadcast_after_misses | 3 | Then every tailor in the city sees the order; first to accept gets it |
| admin_alert_hours | 2 | Admin is alerted if nobody takes an open order |
| unassigned_cancel_hours | 24 | Order auto-cancels (refund marked) if nobody takes it |
| probation_max_active / normal_max_active / probation_good_reviews | 2 / 10 / 3 | New tailors: 2 open orders until 3 ratings of 4+ stars |
| low_rating / low_rating_min_reviews | 3.5 / 3 | Pause and flag below 3.5 stars |
| late_pause_count / late_credit | 2 / 200 | Pause after 2 late orders; customer gets PKR 200 credit per late order |
| owed_limit | 5000 | Cash-order tailors are paused if they owe more commission than this |
| payout_hold_hours | 48 | Prepaid payout released 48 h after delivery, or sooner when the customer confirms |
| referral_credit | 100 | Both customers get PKR 100 after the new customer's first delivered order |

## What still needs a person

- **Checking JazzCash/EasyPaisa transaction IDs.** Without a payment gateway, nobody verifies them automatically. Spot-check them against your SMS.
- **Sending payouts.** The Admin tab lists who to pay and their wallet number. You send the money by Raast/JazzCash, then tap **Mark paid**.
- **Confirming commission payments** from tailors who collected cash.
- **Customer problems and paused tailors.** These appear in the Admin tab.
- **CNIC checks.** Photo upload is not built yet (the database has fields for it). Without paid NADRA checks, someone has to look at the photos.
