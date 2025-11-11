#!/bin/sh

export KUBECONFIG=~/.kube/config_kind

export namespace=ingress-nginx

if kubectl cluster-info > /dev/null 2>&1; then
	if kubectl get namespace $namespace > /dev/null 2>&1; then
		#kubectl delete all --all --namespace $namespace --ignore-not-found
		kubectl delete namespace $namespace --ignore-not-found
	fi
	
	kubectl create namespace ingress-nginx

	kubectl annotate namespace ingress-nginx kubectl.kubernetes.io/last-applied-configuration='{}'

	# Make sure to align the ingress-nginx version with the cluster version: https://github.com/kubernetes/ingress-nginx
	#kubectl -n ingress-nginx apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml
	#kubectl -n ingress-nginx apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.13.4/deploy/static/provider/kind/deploy.yaml
	kubectl -n ingress-nginx apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.14.0/deploy/static/provider/kind/deploy.yaml
	
	# TODO: Convert the following into a help template download (This might not be relevant or possible - confirm)
	#curl https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml > ./ingress-nginx/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml
	
	# TODO: if the following line is not found, then add it:
	# nodeSelector:
		#kubernetes.io/hostname: "kind-control-plane"
	
	#kubectl -n ingress-nginx apply \
	#	-f ./ingress-nginx/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml

	kubectl wait --namespace ingress-nginx \
		--for=condition=ready pod \
		--selector=app.kubernetes.io/component=controller \
		--timeout=90s

	#kubectl wait pod \
	#	--namespace ingress-nginx \
	#	--for=condition=ready \
	#	--all \
	#	--timeout=90s
fi



