.PHONY: up down status

up:      ## start both local clouds (k3s in docker)
	./scripts/clusters.sh up

down:    ## remove both
	./scripts/clusters.sh down

status:
	./scripts/clusters.sh status
