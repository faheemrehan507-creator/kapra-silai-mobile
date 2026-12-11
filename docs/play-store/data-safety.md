# Kapra Silai: Data safety and App content answers

Use these in Play Console > Policy > App content. They match https://kaprasilai.pk/privacy.html.
If the app changes what it collects (for example the new backend, login OTP, GPS location, or a payment SDK), update both the form and the privacy policy.

## Data safety form

**Does your app collect or share any of the required user data types?** Yes

**Is all of the user data collected by your app encrypted in transit?** Yes (the app only talks to https:// addresses; cleartext traffic is turned off)

**Do you provide a way for users to request that their data is deleted?** Yes, by URL: https://kaprasilai.pk/delete-account.html

**Data types collected** (for each: Collected = Yes, Shared = No, Processed ephemerally = No, Required (users can't turn off) = Yes for name, phone and address; Optional for the rest):

| Category | Data type | Purposes |
|---|---|---|
| Personal info | Name | App functionality, Account management |
| Personal info | Phone number | App functionality, Account management |
| Personal info | Address | App functionality |
| Personal info | Other info (body measurements) | App functionality |
| Financial info | Purchase history | App functionality |
| Messages | Other in-app messages | App functionality |
| Photos and videos | Photos (tailors' shop photos only, if tailors upload them) | App functionality |
| App activity | Other user-generated content (reviews, ratings) | App functionality |

"Shared" means sent to a third party. Sending an order to the tailor the user chose is part of the service the user asked for, which Play counts as not sharing.

Not collected: location, contacts, device IDs, advertising ID, crash logs/analytics, payment card or wallet details, health, files.

## Other App content questions
- **Privacy policy**: https://kaprasilai.pk/privacy.html
- **Ads**: No, the app does not contain ads.
- **App access**: All functionality is available without special access. (If you later add OTP login, give Google a test phone number and code here.)
- **Content rating** (IARC questionnaire): category "Utility, Productivity, Communication, or Other". Answer No to violence, sexual content, language, drugs, gambling. Answer **Yes** to "users can interact or exchange information" (customers chat with tailors). Users can share their location: No. Expected rating: Everyone / PEGI 3.
- **Target audience**: 18 and over (or 13+). Do not choose under 13; that triggers the Families policy.
- **News app**: No.
- **Government app**: No.
- **Financial features**: None (the app does not provide loans, banking or wallets itself; JazzCash/EasyPaisa payments happen in their own apps).
- **Health**: No health features.
- **Data safety**: see above.
