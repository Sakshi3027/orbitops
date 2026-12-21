# backups, and proving they restore

every prod data namespace runs a nightly `pg_dump` of each database (the
ledger's own postgres, conveyor's, the activity service's) into a backup
volume, keeping a week (`charts/data/templates/backups.yaml`). a run writes
under a temporary name and only becomes a backup when every dump finished,
so a job that dies halfway never looks like one.

in the cloud the same job writes to s3 / gcs instead of a volume, on top of
what the managed databases already keep: rds and cloud sql both do point in
time recovery from their own logs. logical dumps are still worth having:
they survive a deleted instance, a wrong region, and a bad migration that
point in time recovery would faithfully replay.

## the restore test

a backup nobody has restored is a hope. `scripts/backup-restore-test.sh`:

1. reads the live ledger's books: transfer and entry counts, that entries
   sum to zero (every transfer moves money, never makes it), that every
   account's balance equals the sum of its entries, and an md5 over every
   entry
2. runs the backup job now
3. starts a brand new postgres that has never seen the ledger, restores the
   dump into it
4. reads the same books from the restored copy and compares

result on the aws cluster:

| | live | restored |
|---|---|---|
| transfers | 108 | 108 |
| entries | 216 | 216 |
| entries sum to | 0 | 0 |
| accounts whose balance disagrees with their entries | 0 | 0 |
| fingerprint | a1919cb2e6e6… | a1919cb2e6e6… |

| step | time |
|---|---|
| backup job, all three databases | 8.1s |
| ledger dump size (compressed) | 56 KB |
| restore into the fresh postgres | 0.5s |

the numbers are small because the data is: this ledger holds the test
traffic of the last day. what the test proves is the path, not the speed.

## the first run failed, usefully

the first backup jobs couldn't connect to the ledger's database at all:
"connection refused", while every long running pod reached it fine. new
pods start before the network policy controller has added them to the
allow lists, and a job that connects in its first second gets refused. the
job now waits up to a minute for the database to answer before dumping.
anything short lived in a namespace with default deny policies needs the
same patience.
