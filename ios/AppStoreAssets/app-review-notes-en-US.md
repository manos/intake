# Intake Journal: App Review Information

## Notes to paste into App Store Connect

**1. Physical-device demonstration:** [Insert the recording link or attached filename after recording.] The recording begins with launching the submitted build on a physical iPhone. It shows offline logging, journal history, and optional account registration, sign-in, sync, and deletion.

**2. Purpose and audience:** Intake Journal is for individuals who want to remember what they took, how much, and when. One tap records the time and amount. Each day shows totals for the items the user defined alongside their personal notes. The app is for the general public.

**3. How to test:** No account, server, or sample file is required. On **Today**, tap **Add item**. Enter **Water** as the name, **mL** as the units, and **250** as the default amount. Save, then tap **Water** twice. Today shows two timestamped entries and a **500 mL** total. Tap **Edit Daily Journal**, enter a note, and save. Open **Journal** or **History** to see the saved information.

**Optional sync:** Intake has **no public sync service for customers**. People who want sync must run their own Intake server. The following temporary server is provided specifically for App Review: **[Insert the review server HTTPS URL, including the port.]** Under **Settings → Sync → Connect to server**, enter that address and the credentials supplied in App Review’s **Sign-in Information** fields. If prompted, select **Sync this journal**. There is one account type.

To test registration and deletion without disabling the supplied reviewer login, enter the same address, tap **Check signup availability**, enable **Create account**, and register a new username. Sign out and sign back in with that new account. Under **Settings → Sync**, tap **Delete server account → Permanently delete server account**. This removes that account and its journal from the server and revokes its sessions. The **Keep a local copy** switch controls whether the journal stays on this iPhone.

**4. Services and content:** The iPhone app stores entries in SQLite on the device. The optional self-hosted Intake server handles authentication and sync. Apple Keychain stores the device’s session token. The journal can be included in ordinary iCloud device backups if enabled. The app uses no external medical data provider, third-party login provider, payment processor, or AI service. There are no in-app purchases or paid feature gates. Journal entries are private. Users cannot publish them, message one another, or browse other users’ entries. There is no public content or user interaction to report or block.

**5. Regions:** The features and content are the same in every region where the app is available.

**6. Medical services and third-party material:** Intake records information entered by the user. It does not diagnose, prescribe, recommend doses, or provide clinical care. It does not supply a drug database or licensed medical content.

## Recording checklist (not part of the Notes field)

Test the submitted build on a physical iPhone running the latest publicly available iOS. Use only synthetic journal data. Start the screen recording on the Home Screen, then launch Intake.

1. Follow the Water example above. Pause on the 500 mL total, save a Daily Journal note, and show it in History.
2. Show account registration with a fresh username, sync, sign out, and sign back in. Use a disposable recording account for deletion, not the reviewer's login.
3. Show the final deletion confirmation and the signed-out state. Before resubmission, verify the separate reviewer login on cellular with Tailscale off.
