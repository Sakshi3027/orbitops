# orbitops

running my services on two clouds (aws and gcp) with terraform, kubernetes, helm and argo cd. work in progress.

the services it deploys:
- [raft-kv](https://github.com/Sakshi3027/raft-kv), a replicated key value store in go
- [payments-ledger](https://github.com/Sakshi3027/payments-ledger), a double entry ledger in java
- [conveyor](https://github.com/Sakshi3027/conveyor), a job queue in rust
