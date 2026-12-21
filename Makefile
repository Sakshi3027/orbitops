.PHONY: up down status images platform apps gitops router

up:      ## start both local clouds (k3s in docker)
	./scripts/clusters.sh up

down:    ## remove both
	./scripts/clusters.sh down

status:
	./scripts/clusters.sh status

images:  ## load platform images into both clusters
	./scripts/clusters.sh images

platform: images  ## namespaces, quotas, ingress, argo cd and monitoring on both clusters, through terraform
	# on brand new clusters the ingress webhook can lag its own controller, so
	# a first apply that trips on it gets one more go
	cd terraform/envs/local && terraform init -input=false >/dev/null && \
	  url=http://$$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' orbit-aws):30090/api/v1/write && \
	  { terraform apply -auto-approve -var central_metrics_url=$$url || \
	    { sleep 30; terraform apply -auto-approve -var central_metrics_url=$$url; }; }

gitops:  ## hand the apps to argo cd: secrets, in-cluster git server, push
	./scripts/gitops.sh

apps:    ## data services and the three apps on both clusters, with helm
	./scripts/deploy-local.sh

router:  ## global router on this machine in front of both clouds (port 8080, admin 9101)
	./scripts/router.sh start
