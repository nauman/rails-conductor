---
title: Charge for a hosted Conductor
description: Plans, Stripe, trials and failed payments, for whoever runs Conductor as a service.
order: 90
---

For whoever runs Conductor as a service for other people. A self-hosted install needs none of this:
without the two Stripe keys there is no billing page, no limit and no banner.

Your own organizations are never charged. Billing applies to people who signed up, and to customers
you created under **Admin**.

## Plans

Plans, prices, limits, trial and grace days are in `config/plans.yml`. The pricing page, the limits
and Stripe all read that file. After changing an amount, run the setup below again. New customers pay
the new price; people already subscribed keep theirs.

## Set it up in Stripe's test mode first

Needs: a Stripe account, and its **test** keys (`sk_test_…`, `pk_test_…`).

1. Set `STRIPE_SECRET_KEY` and `STRIPE_PUBLISHABLE_KEY`.
2. Make the plans and the customer portal in Stripe. Safe to run again:

   ```bash
   bin/rails billing:setup   # creates products, prices and portal settings in Stripe
   ```

3. In Stripe, add a webhook endpoint for `https://<your host>/webhooks/stripe` with API version
   `2026-12-16.endive` and these events, and set `STRIPE_WEBHOOK_SECRET` to its signing secret:
   `checkout.session.completed`, `customer.subscription.created`, `.updated`, `.deleted`, `.paused`,
   `.resumed`, `invoice.paid`, `invoice.payment_failed`.
4. Walk through it as a customer: choose a plan and pay with the test card `4242 4242 4242 4242`,
   change plan, cancel. For a failed payment use Stripe's test clocks with the card
   `4000 0000 0000 0341`.
5. Do all of this with an organization made for it, and delete that one **before** you switch to live
   keys. Stripe's live mode does not know a customer from test mode, so it could not pay any more.

**Before you turn it on where customers already are:** their trial starts that day. Give the ones you
invoice yourself a plan under **Admin** on the same day.

For the real thing, repeat with live keys and a live webhook. `billing:setup` refuses a live key
unless you add `LIVE=yes`.

| Setting | What it is |
| --- | --- |
| `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET` | Secrets. Both set means billing is on |
| `STRIPE_PUBLISHABLE_KEY` | For the card check at sign-up |
| `STRIPE_TAX=1` | Let Stripe work out tax. Turn Stripe Tax on in Stripe first |

## What happens when

| | |
| --- | --- |
| Trial | Starts after the card check, or when an invited customer joins. It never charges by itself |
| Payment fails | An email and a banner. Everything works for the grace days |
| Grace, trial or subscription ends | No deploys, new servers, new apps or invitations. Running apps are not touched |
| 30 days after that | Scheduled backups stop, with an email a week before |
| Smaller plan | Starts when the paid period ends. Refused if more servers are in use, or more people are in it |

Restoring a backup, reading logs and paying always work. In Stripe, set failed payments to retry for
about two weeks and then cancel, so that both clocks agree.

A customer you invoice yourself: open the organization under **Admin** and give it a plan without
paying.

## If something looks wrong

- Conductor asks Stripe about every subscription once a day, so a lost webhook corrects itself.
- Two live subscriptions for one customer are logged as `[billing] … two live subscriptions`. Refund
  and cancel one in Stripe.
- Somebody asks for their money back within `refund_days` (14) of their **first** payment: the terms
  promise it in full. Refund the payment in Stripe and cancel the subscription there. Conductor hears
  of the cancellation by itself.
- Suspending an organization in Conductor does not stop Stripe from charging it. Cancel there too.

## The public pages

| Page | Shown when |
|---|---|
| `/pricing` | billing is on |
| `/terms`, `/privacy` | `LEGAL_NAME`, `LEGAL_ADDRESS`, `LEGAL_LAW` and `SUPPORT_EMAIL` are all set |

Until then an admin can open `/terms` and `/privacy` as a draft that shows what is missing. **Both are
drafts. Have a lawyer in your country check them before you set the last value.** They live in
`app/views/pages`. `SIGNUP_TERMS_URL` replaces `/terms` at sign-up if you keep your terms elsewhere.

## When a customer leaves

An owner can download everything except the values of secrets, and delete the organization, under
**Organizations**. A subscription has to be cancelled first. Deleting removes Conductor's rows only:
servers, apps and buckets are not touched. Stripe keeps its own records of the customer.
