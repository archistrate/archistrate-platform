helm pull oci://ghcr.io/kagent-dev/kagent/helm/kagent
helm pull oci://ghcr.io/kagent-dev/kagent/helm/kagent-crds
helm pull oci://ghcr.io/kagent-dev/kmcp/helm/kmcp
helm pull oci://ghcr.io/kagent-dev/kmcp/helm/kmcp-crds

helm repo add argo https://argoproj.github.io/argo-helm
helm repo update
helm pull argo/argo-cd
helm pull argo/argo-workflows
helm pull argo/argo-events



Usage:
`tar -xvf <helm_name_version>.tgz`
