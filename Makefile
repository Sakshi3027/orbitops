.PHONY: up down status images platform

up:      ## start both local clouds (k3s in docker)
	./scripts/clusters.sh up

down:    ## remove both
	./scripts/clusters.sh down

status:
	./scripts/clusters.sh status

images:  ## load platform images into both clusters
	./scripts/clusters.sh images

platform: images  ## namespaces, quotas and ingress on both clusters, through terraform
	cd terraform/envs/local && terraform init -input=false >/dev/null && terraform apply -auto-approve
