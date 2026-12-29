# Publishing an app: accounts, costs, rules

What it takes to give a pagurus app to people, per platform. Prices read on 2026-12-28, on the pages linked. pagurus does not sign for these platforms yet: this is what that will need.

## Accounts and yearly costs

| for | needed | cost |
| --- | --- | --- |
| trying an app on your own iPhone | a free Apple account; the app stops after 7 days and has to be installed again ([limits](https://developer.apple.com/support/compare-memberships/)) | 0 |
| iPhones: TestFlight and the App Store | [Apple Developer Program](https://developer.apple.com/programs/whats-included/) | 99 USD a year |
| macOS without a warning, outside the App Store | the same membership: a Developer ID certificate and notarisation | included |
| Windows, Microsoft Store | an individual developer account, [free](https://learn.microsoft.com/en-us/windows/apps/publish/whats-new-individual-developer) | 0 |
| Windows, a signed download | [Azure Artifact Signing](https://azure.microsoft.com/en-us/pricing/details/artifact-signing/), Basic: 9.99 USD a month (from [Azure's price list](https://prices.azure.com/api/retail/prices?$filter=contains(productName,'Signing')), where it still has its old name, Trusted Signing). [Open to](https://learn.microsoft.com/en-us/azure/artifact-signing/quickstart) organisations in the US, Canada, the EU, the UK and some other countries, but to individuals only in the US and Canada | about 120 USD a year |

One Apple membership covers every app, on iOS and macOS.

## Unsigned apps

- **macOS** blocks a downloaded app until the user allows it in System Settings, under Privacy & Security.
- **Windows** shows a SmartScreen warning that the user can pass.
- **iOS** does not install an unsigned app at all.

## The App Store's rules that matter here

From the [review guidelines](https://developer.apple.com/app-store/review/guidelines/):

- **4.2, minimum functionality**: an app must "elevate it beyond a repackaged website". A game is on the right side of this if it feels like one. What helps: it starts and plays something without a network (the files are in the app already), it has no website furniture (cookie banner, "install the app", links out for its main functions), it fits the phone (the notch, touch, sound, no zoom by accident), and it uses something of the device, such as haptics, notifications or Game Center. Say in the review notes what is in the app itself. It stays a judgement by a person: nothing guarantees it.
- **3.1.5, wallets**: an app that stores virtual currency has to come from a developer enrolled as an organisation, not an individual. That concerns an app with a wallet inside. A game that signs in through `accounts.etherplay.io` has none: the wallet is on that website, opened in the player's own browser, and the app holds only a local key of its own. (Signing in so is not tried on Apple's systems yet.) Apple decides at review.
- **3.1.1, NFTs**: owning one may not unlock features in the app.
- **4.8, signing in**: an app that offers Google or a similar login must also offer one that keeps the user's email private, such as Sign in with Apple.
- **4.2.6**: an app made with an app generator has to be submitted by whoever provides its content.

## Secrets on GitHub

When signing is added, a workflow will read these from the repository's secrets. Nobody else needs to see them, and they never go in a chat, a commit or a log. Each is set from a file with `gh secret set <NAME> --repo <owner>/<repo> < file`, or in the repository's Settings, under Secrets and variables, Actions.

| secret | what it is | where it comes from |
| --- | --- | --- |
| `APPLE_API_KEY`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID` | a key that signs, notarises and uploads | App Store Connect, Users and Access, Integrations |
| `APPLE_TEAM_ID` | the membership's team | the membership page of the Apple Developer account |

These names are a proposal: they are settled when signing is built.
