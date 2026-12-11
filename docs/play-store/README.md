# Putting Kapra Silai on Google Play

What is already done in code:
- `android-app` targets Android 16 (API 36), which Google Play requires for new apps.
- `.github/workflows/play-release.yml` builds a signed **.aab** (Android App Bundle), the only format Play accepts for new apps. Every run gets a higher version code automatically (1000 + run number).
- Privacy policy: https://kaprasilai.pk/privacy.html
- Account deletion page: https://kaprasilai.pk/delete-account.html
- Store listing text: [store-listing.md](store-listing.md)
- Data safety and App content answers: [data-safety.md](data-safety.md)
- Icon 512x512 and feature graphic 1024x500: [graphics/](graphics/)

What only you (the account owner) can do is below. Never share your Google password with anyone, including Claude.

## Step 1. Create a Google Play developer account (one time, USD 25)
1. Open https://play.google.com/console/signup and sign in with the Google account that should own the app.
2. Choose **Yourself** (personal) or **An organization**.
   - Organization needs a D-U-N-S number for a registered business; it skips the testing rule in Step 5.
   - Personal is quicker if you have no registered company.
3. Pay the one-time USD 25 fee with a card that works for international payments.
4. Verify your identity: upload your CNIC (front and back) and verify your phone number and email. This can take a few days.
5. Personal accounts must also verify they have a real Android phone, using the **Play Console app** on your phone.

## Step 2. Create the app
1. Play Console > **Create app**.
2. App name: `Kapra Silai: Tailor at Home`. Default language: English (United States) or English (UK). App, Free.
3. Tick the declarations and create.

## Step 3. Upload key (once)
Google keeps the real signing key (Play App Signing). You sign uploads with an **upload key**. The four GitHub secrets the workflow needs:
`UPLOAD_KEYSTORE_BASE64`, `UPLOAD_KEYSTORE_PASSWORD`, `UPLOAD_KEY_ALIAS`, `UPLOAD_KEY_PASSWORD`
(GitHub repo > Settings > Secrets and variables > Actions).

If you make the key yourself (needs Java installed):
```
keytool -genkeypair -v -keystore kaprasilai-upload.jks -alias upload -keyalg RSA -keysize 2048 -validity 10000
base64 -w0 kaprasilai-upload.jks > kaprasilai-upload.jks.b64     # Windows: certutil -encode kaprasilai-upload.jks out.txt (remove the BEGIN/END lines)
```
Keep the .jks file and its password backed up somewhere safe (Google Drive, USB). If you lose it, you can ask Google to reset the upload key, but it takes a few days.

Do **not** use the old debug keystore that used to be in the workflow: it is public in git history and Play rejects debug-signed bundles.

## Step 4. Build the bundle
1. GitHub > **Actions** > **Build Google Play release (AAB)** > **Run workflow**. Type the version name (for example `4.1.0`).
2. When it finishes (green tick), open the run and download **KapraSilai-play-bundle** under Artifacts. Unzip it to get the `.aab` file.

## Step 5. Testing (required for new personal accounts)
Personal accounts created after November 2023 must run a **closed test with at least 12 testers who stay opted in for 14 days in a row** before production is unlocked.
1. Play Console > Test and release > Testing > **Closed testing** > Create track (or use "Alpha").
2. Testers: make a Google Group or an email list with at least 12 (better 15 to 20) Gmail addresses of friends, family and tailors who use Android phones.
3. Create release > upload the `.aab` > release notes > Save > **Send for review**.
4. Share the opt-in link with testers. Each tester must open the link, tap **Become a tester**, and install the app from Play. Ask them to keep it installed and open it a few times over the 14 days.
5. Use the feedback to fix bugs and upload new builds to the same track (run the workflow again; the version code goes up automatically).
6. After 14 days, Play Console > Dashboard > **Apply for production**, and answer the questions about your test.

(Organization accounts can skip this and go straight to Step 7, but a short internal test first is still a good idea.)

## Step 6. Fill in App content and store listing
- Policy > App content: copy answers from [data-safety.md](data-safety.md) (privacy policy, ads, app access, content rating, target audience, data safety, account deletion).
- Grow users > Store presence > Main store listing: copy from [store-listing.md](store-listing.md), upload `graphics/icon-512.png`, `graphics/feature-graphic-1024x500.png` and 2 to 8 phone screenshots from your phone.
- Make sure **support@kaprasilai.pk** really receives email (set up the mailbox with your domain provider), because it is on the privacy policy and the listing.

## Step 7. Production release
1. Test and release > **Production** > Create new release > add the latest `.aab` (or promote the closed-test release).
2. Countries: Pakistan (add more if you want).
3. Send for review. First reviews usually take a few days, sometimes up to 2 weeks.

## After approval: App Links
Play Console > Test and release > Setup > **App integrity** > App signing: copy the **SHA-256 certificate fingerprint** of the *app signing key* and add it to `.well-known/assetlinks.json` on kaprasilai.pk, so kaprasilai.pk links open the Play version of the app.

## Every later update
Run the workflow, download the new `.aab`, and upload it as a new release. The version code goes up by itself.
