# Native Connections

Open **Settings**, activate the private local profile you intend to use, then open **Connections**. Enrollment and saved connections belong to that profile. Changing profiles retires pending work.

## Prepare a connection

The service owner supplies the exact managed endpoint `http://127.0.0.1:PORT/graphql`, its PID, instance, generation and run ID. Place the fresh status delivery in the selected profile's private `credentials/` directory using the [managed service delivery procedure](migration/saved-service-selection.md#trust-and-enrollment). Enter its 32-character reference in **Edit connection**. Keep the delivery file private.

Enter the account listener's numeric loopback origin `http://127.0.0.1:PORT`, its PID, and the expected account user. The account listener and managed endpoint must use different ports. Get the canonical relying-party origin independently from the account service configuration, such as `https://accounts.example` or `http://localhost:8787`. Enter that origin exactly, including a nondefault port when configured. The app dials the numeric peers. It checks the relying-party origin against the account service before starting either enrollment method.

Choose **Review** and compare the managed identity, account identity and configured relying party shown in Connections. Then choose either enrollment action.

- **Start Device** shows a code and the remaining time. Compare the code with the independent account administrator, who runs `noko auth approve-device CODE USER` against the account's device store. The app polls every five seconds for up to five minutes. Cancel retires the attempt immediately and requests cancellation when the original binding is still current.
- **Sign in with passkey** presents the macOS AuthenticationServices prompt. It requires a supported macOS version, a signed app with the exact `webcredentials:` associated-domain entitlement, and a verified app/site association for the configured HTTPS domain. The app reports Unavailable for unsupported origins or installations. Complete user verification in the macOS prompt to allow the app to send the assertion. Dismissing the prompt retires the attempt.

Enrollment confirms the expected account user and the specific managed run before installing the private session. A service restart, revocation or peer replacement can require fresh enrollment and a fresh delivery. If the app reports unknown server session state, inspect the account service before taking another action. The administrator can revoke a used device by its ID or let its session expire. A lost redemption or logout reply ends the attempt.

## Use and manage connections

- **Direct status** uses the exact enrolled managed endpoint, instance, generation, delivery reference and run ID from the form.
- **List** reads the saved names. Select a row to fill its name. **Show** reads the named binding offline, including when its peers are unavailable.
- **Save as** names the enrolled direct binding with the saved name from the form. Read **List** before a change so the app can check the displayed revision.
- **Use** activates the named connection after checking the saved profile revision, the account session and the managed peer. **Selected status** revalidates the saved choice before showing its run. After reopening Connections, supply the independently configured account origin and expected user again and open **List** to get the current saved revision.
- **Remove** retires the named binding and its private session material. It clears the saved choice if that binding was selected and leaves the delivery file available for inspection. A removed binding can no longer be used directly. **Disconnect** clears the current presentation and stops pending work. Reopen Connections and use **List** to inspect saved bindings.

Use the account service’s administrative controls for server logout and revocation. Connections shows remote run facts within Settings. Remote execution still requires the separate private `execute-v1` grant and the existing `noko run … --submit-stdin` path.
