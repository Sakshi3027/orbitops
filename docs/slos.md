# service level objectives

measured at the global router, the one place every user request passes,
whichever cloud answers it (`monitoring/slo.yaml`, evaluated by the central
prometheus):

- **objective:** 99.5% of requests per app succeed (anything but a 5xx).
  that leaves an error budget of 0.5%
- **window:** 2 days locally, because local prometheus keeps 2 days. the
  rules are the same over 30 days in the cloud
- **alerts:** multiwindow burn rates from the google sre workbook. page when
  the budget burns 14.4x too fast over both the last hour and the last five
  minutes, ticket when it burns 6x too fast over six hours and thirty
  minutes. the short window stops an alert firing for an hour after the
  problem is already gone

## proving the alert fires

`./scripts/failover-test.sh conveyor-down-everywhere` takes the conveyor api
away in both clouds for 30 seconds under steady traffic. there's nowhere to
fail over to, so users get 503s:

| | result |
|---|---|
| requests that failed during the outage | 75 of 77 |
| conveyor burn rate, 5 minute window | 34x |
| ErrorBudgetFastBurn for conveyor | firing |
| ErrorBudgetSlowBurn for conveyor | firing |
| ledger burn rate over the same minutes | 0, no alert |

![slo row during the outage](img/slo-burn.png)

## reading the budget panel honestly

the "error budget left" numbers in that screenshot are far below zero for
conveyor and the ledger, and that's correct. in those two days these
clusters were broken on purpose dozens of times: whole clouds frozen, the
ledger split in two by a premature promotion while the failover logic was
being fixed, canaries that failed half their requests. a real service with
this record would have missed its objective badly, and the panel says so.

that's the point of putting the slo at the router instead of on each
cluster: it counts what users saw, not what any one cluster thinks of
itself.
