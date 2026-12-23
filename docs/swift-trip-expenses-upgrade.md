# Swift group expense upgrade

## Ledger contract

- Existing `totalAmount` and `shares[].amountOwed` are USD ledger values. They remain decodable and compatible with older records.
- New entries preserve `entryCurrencyCode` and `originalAmount`. The optional `chargedAmount` and `chargedCurrencyCode` represent what actually posted to the payer's account. If present, this is the basis of the ledger.
- `ledgerExchangeRate` is USD per unit of the actual charged currency (or receipt currency if no charge is supplied); `ledgerExchangeRateSource` records the source and publication/fetch date. New expenses start with the cached provider rate and lock it in the entry form. Expand **Expense exchange rate** to enter a manual rate or explicitly replace it with the latest provider rate. These changes apply to only that expense. An actual USD card charge needs no estimate: its value is authoritative and both amounts determine the actual receipt-to-charge ratio. Historical entries without receipt amounts keep their original USD ledger value; their saved receipt currency code is retained. The row displays an approximate original value when a rate is available, explicitly marked as estimated, never saved as an exact receipt. If the original currency was not saved, it is marked unknown rather than guessed.
- Expense rows always show the original receipt currency first, with actual card charge and reporting conversion separately when applicable. Users can restore a missing exact historical receipt amount without changing the existing USD ledger by default; a deliberate actual-charge or manual-rate edit can change the ledger. Checklist-linked expenses carry the same exact original-currency metadata through edits and synchronization.
- The trip reporting currency menu suggests destination, profile default, selected and recorded receipt/charge currencies before other currencies. Display rates are separate from each expense's locked rate.
- The reporting currency is a personal per-trip device preference; changing it does not change the USD ledger or original charge. Manual USD-reference rates are device-local, shared across trip reporting on that device, and survive automatic refreshes until reset. Rates come from ExchangeRate-API; the app checks at local midnight while active and when returning to the foreground. iOS does not guarantee an exact midnight wake when the app is suspended.
- Everyone includes the payer; their own share is automatically paid, never adds to outstanding debt. Actual-charge shares are allocated in minor units before conversion. Existing settled shares are preserved for edits that do not alter the financial allocation.
- Tap a participant's balance for a sheet with all their outstanding payments, grouped by the counterparty and showing direction, amounts and dates. Individual payments can be marked paid/unpaid. Mark all settled requires explicit confirmation of all payments (including reciprocal or multi-party obligations, not merely a net amount). The app records status, not actual transfers; it preserves charge amounts, ledger rates and other travelers' unrelated shares.
- The planner has one pinned notification entry with a combined unread count. Opening it shows compact shared-trip updates and received expense events with avatar, date and read state. Inbox RPCs limit history to the latest 100 events for the authenticated recipient's accessible trips. The push queue remains private.

## APNs rollout (not deployed by this PR)

1. Enable Push Notifications for the iOS app identifier in Apple Developer; regenerate its signing profile. Register the embedded `com.iitslamaa.TravelScoreriOS.ExpenseNotificationService` extension identifier and sign it. The app uses development APNs in Debug and production APNs in Release.
2. Apply the new Supabase migration to staging first. It adds restricted device registration and an idempotent outbox on shared-trip row updates. Edits/deletions are not new notification events, existing historical expenses are not sent on initial share, and the actor is excluded.
3. Configure server-only Edge Function secrets: `APNS_PRIVATE_KEY` (p8 contents), `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC` (app bundle identifier), `TRIP_PUSH_WORKER_SECRET` (high-entropy random secret). Never commit key material.
4. Deploy `trip-expense-push`. Configure Supabase Cron to POST to the function once per minute with `Authorization: Bearer <TRIP_PUSH_WORKER_SECRET>`. Store the secret in Supabase Vault; do not paste it into a checked-in SQL file. The worker leases pending events and retries transient delivery errors.
5. Grant notifications on two signed-in test devices. Add one uniquely named expense to their existing shared trip. Verify exactly one notification on the recipient, none on the actor, and the photo attachment (if the author has an accessible HTTPS avatar). Edit the expense and confirm no second new-expense alert. Check signout removes the device association. Test on a physical device before production release.

## Manual regression checklist

- Add a new expense without a name: Add remains disabled.
- Use NZD 180 receipt / USD 105 actual charge, two participants: USD ledger is 105; both shares display USD 52.50 and payer is already paid; only the other USD 52.50 is outstanding.
- Switch trip reporting to NZD and manually set 1 USD = 1.7 NZD: total becomes NZD 178.50 and outstanding becomes NZD 89.25 without changing either saved receipt or charged amount.
- Restore the live rate, and verify source and publication date are shown. Simulate an unavailable rate: reporter stays labeled USD, expense saving is blocked if the actual charge cannot be converted.
- Add 100.01 NZD across 3 travelers: minor-unit shares sum to the entered amount. Change category after choosing Selected: chosen share mode is preserved.
- Edit an old expense title: canonical USD amount and share amounts are unchanged. Payer's legacy share is inferred from the ledger and is not a debt.
- Verify long balances fit on vish (iOS 17.5) and iPhone 17, and inspect both receipt/actual amount selectors.

### Refinement regression checks

- Add two NZD receipts with rates 0.60 and 0.65 USD per NZD respectively; note each canonical USD total. Refresh daily provider and switch the display currency. Confirm both canonical totals stay fixed. Open the first expense and explicitly edit its rate; verify the second receipt and charge are unchanged.
- For a two-person trip with debts in both directions, verify the net balance and individual directions in the settlement sheet. For 3+ travelers, settle one share and verify unrelated debts remain open; confirmation of all settles only shares involving the selected traveler. Reopen a paid share; payer's own share must remain paid. Confirm no expense-added notification triggers for settlement edits.
- Verify mixed historical USD and NZD receipts keep their saved original currency. Legacy foreign-currency estimates are explicitly labeled, unknown currency is not guessed, and metadata-only edits preserve ledger values. Restore an exact receipt amount and verify the ledger stays unchanged by default. Verify checklist receipt metadata persists through linking, editing and reopening.
- Verify NZD and USD appear in the suggested section for a New Zealand trip. Tap the fixed planner notification row, dismiss one shared-trip update, and confirm the count decreases; with the staging migration, add a new expense from a second test account and check the recipient inbox and push.
- Check the logged row reads “Paid by [name]”, with no dangling null/interpolation.
