# Payments API (record-payment)

Other apps take the money (Razorpay, UPI, ...). They tell this system what happened; we record it and update the licence.
We do not talk to any payment provider and do not verify the payment: a call with a valid API key is trusted as succeeded.

`POST https://qeiqtmxrjcweiysunkww.supabase.co/functions/v1/record-payment`

Headers: `x-api-key: ld_...` (or `Authorization: Bearer ld_...`), `content-type: application/json`. Optional `x-request-id`.

Body (JSON):
| field | required | notes |
|---|---|---|
| `business_id` or `business_no` | one of them | the business the payment is for |
| `provider` | yes | e.g. `razorpay`, `upi` (stored lowercase, max 50) |
| `payment_id` | yes | the provider's id / UPI reference (max 100). Unique per provider |
| `amount` | yes | greater than 0 |
| `period_months` | yes | 1 to 120. How long this payment buys |
| `currency` | no | 3 letters, default `INR` |
| `paid_on` | no | `YYYY-MM-DD`, default today (IST), within the last year, not in the future |
| `method`, `note` | no | free text |

Licence effect (one active licence per business):
- running **paid** licence: expiry moves on by `period_months` (stacks after the current expiry)
- running **trial**: trial is superseded; a paid licence starts today and ends `period_months` after the trial's effective end
- **expired** or no licence: a paid licence starts today for `period_months`

Responses: `201` recorded, `200` repeat of an already-recorded payment (same details; nothing changes),
`400 invalid_request`, `401 unauthorized`, `404 not_found` (business), `409 conflict` (payment id already recorded with different details), `429 rate_limited` (20 failed keys from one IP per hour).
Success body: `{ ok, duplicate, payment_id, licence_id, plan, licence_expiry_date }`.

Safe to retry: the same `provider` + `payment_id` is never recorded twice.

Keys: created by the app owner (`cmd_create_api_client`), shown once, stored only as a SHA-256 hash, can be deactivated (`cmd_set_api_client_status`).
Corrections: `cmd_reverse_payment` adds a reversal row (the original is never changed). It does not change the licence.
Everything is audited with the calling app (`client_id`); refused calls are in `event_log` (`payment.record`, `payment.auth`).


## Paying for a person (migration P)
Licences belong to a person in a business. Add `"user_email": "person@example.com"` to the request to pay for that person; without it the payment goes to the business owner. The person must belong to the business or have an open invite (otherwise `404 not_found`). For an invited person who has not signed in yet, the response has `credited_until_signin: true` and the paid months start the day they join. Renewals extend the person's own licence; an owner's lapse blocks all users of the business.
