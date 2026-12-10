# Kubernetes guide

None of this was run by me (no cluster or Docker daemon was available where I prepared the project). The manifests were checked for YAML syntax only. Commands below are standard, but treat your first run as the real test.

## What each file does

| File | Kind | Purpose |
|------|------|---------|
| `namespace.yaml` | Namespace | A separate "folder" called `wisecow` for all our objects. It also enforces the `restricted` Pod Security Standard, so Kubernetes refuses insecure pods. |
| `configmap.yaml` | ConfigMap | Non-secret settings. Holds `SRVPORT=4499`, which `wisecow.sh` reads. |
| `deployment.yaml` | Deployment | Runs 2 replicas of the container. Rolling updates with zero downtime (`maxUnavailable: 0`), CPU/memory requests and limits, readiness + liveness probes (HTTP GET `/`), and a hardened security context (non-root, read-only filesystem, no capabilities). Two `emptyDir` volumes give the app writable space for its `response` pipe and `/tmp`. |
| `service.yaml` | Service | A stable internal address. Port 80 forwards to the pods' port 4499. Type `ClusterIP` because the Ingress is the public entry. |
| `ingress.yaml` | Ingress | Routes `https://wisecow.example.com` to the Service and terminates TLS using the secret `wisecow-tls`. |
| `cluster-issuer.yaml` | ClusterIssuer x3 | Tell cert-manager how to obtain certificates: self-signed (local test), Let's Encrypt staging, Let's Encrypt production. |

There is **no `secret.yaml`** on purpose. The app needs no secrets, and the TLS secret is created by cert-manager, so nothing sensitive is ever in Git.

Before applying, edit:
1. `deployment.yaml`: replace `DOCKERHUB_USERNAME` with your Docker Hub username.
2. `ingress.yaml`: replace `wisecow.example.com` (two places) with your host name.
3. `cluster-issuer.yaml`: replace `you@example.com` with your email.

## Step A: get a cluster (you do not have one yet)

### Option 1 (recommended): k3s on one AWS EC2 Ubuntu instance
k3s is a small, real Kubernetes. It already includes the **Traefik** ingress controller, which is what `ingress.yaml` uses.

1. Launch an EC2 instance: Ubuntu 22.04 or 24.04, `t3.small` or bigger (2 GB RAM minimum), and a security group allowing inbound **22, 80, 443** (and 6443 only if CD must reach it, see below).
2. On the instance:
   ```bash
   curl -sfL https://get.k3s.io | sh -
   sudo k3s kubectl get nodes                # wait until STATUS is Ready
   mkdir -p ~/.kube && sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config && sudo chown $USER ~/.kube/config
   kubectl get pods -A                       # traefik pods should be Running
   ```
   After this, plain `kubectl` works.

### Option 2: local testing with kind (Docker required)
```bash
# install kind and kubectl first (see kind.sigs.k8s.io)
kind create cluster --name wisecow
kubectl get nodes
```
kind has no ingress controller by default, so for kind use `kubectl port-forward` (below) to test the app, and skip Ingress/TLS.

### Option 3: AWS EKS (cloud)
```bash
eksctl create cluster --name wisecow --region <REGION> --nodes 2 --node-type t3.small
```
EKS costs money (control plane plus nodes); delete it afterwards with `eksctl delete cluster --name wisecow --region <REGION>`. You would also need to install an ingress controller (for example Traefik via Helm).

> **Heads-up:** the popular `ingress-nginx` controller was retired by the Kubernetes project in March 2026 and no longer gets security fixes ([Kubernetes announcement](https://kubernetes.io/blog/2026/01/29/ingress-nginx-statement/)). That is why this project uses Traefik.

## Step B: deploy the app

Run from the **project root** (the folder that contains `kubernetes/`).

```bash
kubectl apply -f kubernetes/namespace.yaml
kubectl apply -f kubernetes/configmap.yaml
kubectl apply -f kubernetes/deployment.yaml
kubectl apply -f kubernetes/service.yaml
kubectl -n wisecow rollout status deployment/wisecow
```
Expected: `deployment "wisecow" successfully rolled out`.

Verify:
```bash
kubectl -n wisecow get pods -o wide        # 2 pods, READY 1/1, STATUS Running
kubectl -n wisecow get deployment,svc
kubectl -n wisecow logs deploy/wisecow     # "Wisdom served on port=4499..."
```

Test without Ingress (works on any cluster, run on your own machine or the EC2 box):
```bash
kubectl -n wisecow port-forward svc/wisecow 8080:80 &
curl -i http://localhost:8080              # expect HTTP/1.1 200 and a cow
```

## Step C: HTTPS with Ingress and cert-manager

### What TLS is, in simple words
TLS encrypts traffic between the browser and the server, and a **certificate** proves the server really owns the domain name. A certificate comes with a **private key** that must stay secret. In Kubernetes both are stored in a Secret of type `kubernetes.io/tls` (fields `tls.crt` and `tls.key`). The Ingress controller reads that Secret and performs TLS, then sends plain HTTP to the pod. Wisecow itself speaks only HTTP, so TLS ends at the Ingress. This is called **TLS termination**.

**cert-manager** is a Kubernetes add-on that requests certificates (for example from Let's Encrypt), creates that Secret and renews it before expiry, so nobody ever has to commit a key to Git.

### Install cert-manager
Look up the newest version at https://github.com/cert-manager/cert-manager/releases and use it below (`v1.16.2` is only an example of the format).
```bash
CERT_MANAGER_VERSION=v1.16.2
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml
kubectl -n cert-manager get pods            # wait for 3 pods Running
kubectl apply -f kubernetes/cluster-issuer.yaml
kubectl get clusterissuer                   # READY should be True
```

### Choose how you get the certificate

**Path 1: real certificate (Let's Encrypt), needs a domain**
1. Point a DNS A record for your host at the EC2 public IP. No domain? Use a free wildcard DNS name such as `wisecow.<EC2-PUBLIC-IP-with-dashes>.nip.io` (for IP 3.4.5.6 that is `wisecow.3-4-5-6.nip.io`; confirm the format at nip.io).
2. Put that host in `ingress.yaml`. Keep `cert-manager.io/cluster-issuer: letsencrypt-staging` first (staging certificates are not trusted by browsers but have no rate limit). When it works, change it to `letsencrypt-prod`, delete the secret (`kubectl -n wisecow delete secret wisecow-tls`) and re-apply.
3. `kubectl apply -f kubernetes/ingress.yaml`

**Path 2: local self-signed certificate, no domain**
1. In `ingress.yaml` set the annotation to `cert-manager.io/cluster-issuer: selfsigned-issuer` and the host to `wisecow.local`.
2. `kubectl apply -f kubernetes/ingress.yaml`

**Path 3: you already have a certificate and key files** (never commit them):
```bash
kubectl -n wisecow create secret tls wisecow-tls --cert=path/to/tls.crt --key=path/to/tls.key
```
and remove the `cert-manager.io/cluster-issuer` annotation from the Ingress.

### Verify HTTPS
```bash
kubectl -n wisecow get ingress                      # ADDRESS filled in
kubectl -n wisecow get certificate                  # READY should become True (can take 1-2 minutes)
kubectl -n wisecow describe certificate wisecow-tls # look at Events if not ready
kubectl -n wisecow get secret wisecow-tls           # TYPE kubernetes.io/tls

# Real certificate with a real domain:
curl -vI https://<YOUR_HOST>
# Staging or self-signed certificate (-k means "accept an untrusted certificate", testing only):
curl -vkI https://<YOUR_HOST>
# Self-signed with no DNS: send the host name to the node's IP yourself
curl -vk --resolve wisecow.local:443:<NODE_IP> https://wisecow.local
```
In the `-v` output, look for `SSL connection using TLSv1.3`, the certificate `subject`/`issuer`, and `HTTP/2 200` or `HTTP/1.1 200`.

## Step D: CD from GitHub Actions

1. Create the base64 kubeconfig secret. On the EC2/k3s machine, the kubeconfig points at `127.0.0.1`, so first copy it and change the `server:` line to `https://<EC2-PUBLIC-IP>:6443`, open port 6443 in the security group (ideally only to GitHub's IP ranges, or use a self-hosted runner), then:
   ```bash
   base64 -w0 kubeconfig-edited.yaml
   ```
   Paste the output into the `KUBE_CONFIG` repository secret. If k3s's certificate does not include your public IP, start k3s with `--tls-san <EC2-PUBLIC-IP>` (set `INSTALL_K3S_EXEC="--tls-san <IP>"` when installing).
2. Push to `main`. CI builds and pushes, then CD applies the manifests and waits for the rollout.

## Troubleshooting

```bash
kubectl -n wisecow get pods                       # status overview
kubectl -n wisecow describe pod <pod-name>        # read the "Events:" section at the bottom
kubectl -n wisecow logs <pod-name>                # current logs
kubectl -n wisecow logs <pod-name> --previous     # logs of the crashed run
kubectl -n wisecow get events --sort-by=.lastTimestamp
kubectl -n wisecow get endpoints wisecow          # empty = Service finds no Ready pods (label mismatch or probe failing)
kubectl -n wisecow rollout history deployment/wisecow
kubectl -n wisecow rollout undo deployment/wisecow
```

| Error | Meaning | Fix |
|-------|---------|-----|
| `ImagePullBackOff` / `ErrImagePull` | Kubernetes cannot download the image | Check the image name and tag in `deployment.yaml` (did you replace `DOCKERHUB_USERNAME`?). Does `docker pull <image>` work from your machine? Is the repo private? If so create an image pull secret: `kubectl -n wisecow create secret docker-registry regcred --docker-username=... --docker-password=<TOKEN> --docker-server=https://index.docker.io/v1/` and add `imagePullSecrets` to the pod spec. |
| `CrashLoopBackOff` | Container starts then exits repeatedly | `kubectl logs --previous`. For Wisecow, "Install prerequisites." means cowsay/fortune/nc are missing from the image (check `docker run` locally). A "Permission denied" message points to a non-writable working directory. |
| `Running` but `0/1 Ready` | Readiness probe fails | `describe pod`. Is the app on the port in the probe? Wisecow is single-threaded, so very frequent probes can fail. |
| Pod `Pending` | No node has enough CPU/memory | `describe pod` shows `Insufficient cpu/memory`; use a bigger node or lower the requests. |
| `CreateContainerConfigError` | A ConfigMap or Secret is missing | Apply `configmap.yaml` before the deployment. |
| Pod rejected: `violates PodSecurity` | Namespace enforces `restricted` | The Deployment already complies; this appears if you edit the security context. |
| Ingress: 404 from Traefik | Host name does not match | `curl` must send the same `Host` header as in the Ingress. |
| Certificate not Ready | Challenge failing | `kubectl describe challenge -A` and `kubectl -n cert-manager logs deploy/cert-manager`. Let's Encrypt must reach port 80 on your host name from the internet. |

Clean up: `kubectl delete -f kubernetes/ingress.yaml -f kubernetes/service.yaml -f kubernetes/deployment.yaml -f kubernetes/configmap.yaml -f kubernetes/namespace.yaml`.
