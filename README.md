# Accuknox DevOps Trainee Practical Assessment

Wisecow (a tiny "cow wisdom" web server) is containerised with Docker, deployed to Kubernetes with HTTPS, and built and deployed by GitHub Actions. Part 2 adds two Bash scripts.

| Part | What | Where |
|------|------|-------|
| 1 | Docker image | `Dockerfile`, `.dockerignore` |
| 1 | Kubernetes + TLS | `kubernetes/` |
| 1 | CI/CD | `.github/workflows/` |
| 2 | System health monitor, application health checker | `scripts/` |
| - | Interview notes and 20 Q&A | `docs/INTERVIEW.md` |

## Project structure

```
accuknox-devops-assessment/
├── Dockerfile
├── .dockerignore
├── .gitignore
├── wisecow.sh                  # the application (from nyrahul/wisecow, one small change - see below)
├── LICENSE                     # Apache-2.0, copied from the upstream repo
├── README.md
├── docs/INTERVIEW.md
├── kubernetes/
│   ├── namespace.yaml
│   ├── configmap.yaml
│   ├── deployment.yaml
│   ├── service.yaml
│   ├── ingress.yaml
│   ├── cluster-issuer.yaml     # cert-manager issuers (TLS)
│   └── README.md
├── scripts/
│   ├── system-health-monitor.sh
│   ├── application-health-checker.sh
│   └── README.md
└── .github/workflows/
    ├── docker-build-push.yml   # CI
    └── kubernetes-deploy.yml   # CD
```

## 1. How the application works (from the real source)

`wisecow.sh` is the whole application: 46 lines of Bash.

- **Port:** `SRVPORT=4499`. I changed this one line to `SRVPORT=${SRVPORT:-4499}` so the port can be set from a ConfigMap. The default is unchanged.
- **Dependencies:** `cowsay`, `fortune` (checked at start-up; it exits with "Install prerequisites." if missing) and `nc` (netcat).
- **Important detail:** the script runs `nc -lN`. The `-N` flag exists only in **OpenBSD netcat**, so the image installs `netcat-openbsd`.
- **Loop:** `cat response | nc -lN 4499 | handleRequest`. `nc` waits for one connection, sends the request to `handleRequest`, which runs `fortune`, pipes it through `cowsay`, and writes an HTTP response into a named pipe (`response`). `cat` feeds that back to `nc`, which sends it to the browser. Then the loop repeats.
- **Consequences:** it speaks plain HTTP only (no TLS), it answers **one request at a time**, and it creates the `response` pipe in its current directory, so that directory must be writable.

Facts I checked by actually running the script (on Ubuntu, natively, not in Docker): it returns `HTTP/1.1 200` with a cow, `SRVPORT=5555` changes the port, and two requests fired back-to-back can lose one because the server needs a few milliseconds to re-open the port. Because of this the Kubernetes probes are gentle (every 10-20 s).

## 2. Docker

Run these from the project root (the folder containing the `Dockerfile`). You need Docker installed. On an Ubuntu EC2 instance: `sudo apt-get update && sudo apt-get install -y docker.io && sudo usermod -aG docker $USER`, then log out and back in.

Why each Dockerfile line exists is explained in comments inside the file. In short: slim Debian base, only the five packages the script needs (note `fortunes-min`: without it `fortune` has no text to print), `/usr/games` added to PATH, non-root user (UID 10001), `tini` as PID 1 so the container stops quickly, port 4499 documented with `EXPOSE`.

```bash
# Build
docker build -t wisecow:local .

# Run (host port 8080 -> container port 4499)
docker run -d --name wisecow -p 8080:4499 wisecow:local

# Test
docker ps
curl -i http://localhost:8080
docker logs wisecow
docker exec wisecow id            # expect uid=10001(wisecow)

# Clean up
docker rm -f wisecow
```

Expected output of `curl`: `HTTP/1.1 200` followed by `<pre>` and a cow speaking a fortune.

> **Not verified:** the sandbox I prepared this in has no running Docker daemon, so **I did not build this image**. I validated each assumption by running the script natively and checking the package dependencies, but you must run `docker build` yourself. If it fails, send me the error.

### Push to Docker Hub

1. Create an account at hub.docker.com and a repository named `wisecow` (public).
2. Create an access token: Account Settings > Personal access token > New (Read & Write). Use it instead of your password.

```bash
docker login -u <DOCKERHUB_USERNAME>        # paste the token when asked for the password
docker tag wisecow:local <DOCKERHUB_USERNAME>/wisecow:latest
docker push <DOCKERHUB_USERNAME>/wisecow:latest
```

Verify: open `https://hub.docker.com/r/<DOCKERHUB_USERNAME>/wisecow/tags`, or run `docker pull <DOCKERHUB_USERNAME>/wisecow:latest` on another machine.

## 3. Kubernetes and TLS

See [`kubernetes/README.md`](kubernetes/README.md) for the full guide: creating a local cluster (kind) or a cloud cluster (EKS), installing ingress-nginx and cert-manager, deploying, enabling HTTPS, and troubleshooting.

Short version:
```bash
kubectl apply -f kubernetes/namespace.yaml -f kubernetes/configmap.yaml -f kubernetes/service.yaml -f kubernetes/deployment.yaml -f kubernetes/ingress.yaml
kubectl -n wisecow rollout status deployment/wisecow
```
Before applying, replace `DOCKERHUB_USERNAME` in `deployment.yaml` and the host `wisecow.example.com` in `ingress.yaml`.

## 4. CI/CD with GitHub Actions

### CI: `.github/workflows/docker-build-push.yml`
- Triggers: push to `main`, pull requests to `main`, and manual run.
- Steps: checkout, build the image, **smoke test it** (start the container, expect HTTP 200), then (push to `main` only) log in to Docker Hub with secrets and push the tags `latest` and the full commit SHA.
- Pull requests only build and test; they never push or touch secrets.
- Error handling: it fails early with a clear message if a secret is missing, prints container logs if the smoke test fails, has a 15-minute timeout, and cancels superseded runs.

### CD: `.github/workflows/kubernetes-deploy.yml`
- Triggers automatically when the CI workflow finishes **successfully** on `main` (or manually).
- Steps: checkout that exact commit, build a kubeconfig from a secret, apply the manifests with the image set to `<user>/wisecow:<commit SHA>`, wait for `kubectl rollout status`, and on failure print diagnostics and run `kubectl rollout undo`.

### Repository secrets (Settings > Secrets and variables > Actions > New repository secret)

| Secret | Value | Needed by |
|--------|-------|-----------|
| `DOCKERHUB_USERNAME` | your Docker Hub username | CI, CD |
| `DOCKERHUB_TOKEN` | Docker Hub access token (Read & Write) | CI |
| `KUBE_CONFIG` | your kubeconfig file, base64 encoded: `base64 -w0 ~/.kube/config` | CD |

**Important limits of CD:** GitHub's runners are on the internet, so they can only deploy to a cluster whose API server is publicly reachable (for example EKS with a public endpoint). A cluster on your laptop (kind/minikube) is **not** reachable; for that, use a self-hosted runner (change `runs-on: ubuntu-latest` to `runs-on: self-hosted`). For production, create a dedicated ServiceAccount with limited permissions in the `wisecow` namespace and put *its* kubeconfig in the secret, not your admin one.

> **Not verified:** I could not run the workflows (they need your GitHub repo, secrets and a cluster). I checked their YAML syntax only. Your first run on GitHub is the real test; check the Actions tab.

## 5. Scripts (Part 2)

Details and test commands are in [`scripts/README.md`](scripts/README.md). Both were run and tested in my sandbox.

```bash
./scripts/system-health-monitor.sh                         # one check, thresholds 80%
./scripts/application-health-checker.sh -u http://localhost:8080 -i 5 -n 3
```

## 6. Push to GitHub

The assessment asks for a **public** repository. Your username: `sarathshankar452`. Run everything from the project root.

1. **Create the repo:** github.com > New repository > name `accuknox-devops-assessment` > **Public** > do **not** tick README, .gitignore or license (we already have them) > Create.
2. **Configure Git (once):**
   ```bash
   git config --global user.name "Your Name"
   git config --global user.email "you@example.com"
   ```
3. **Initialise, add, commit:**
   ```bash
   cd accuknox-devops-assessment
   git init -b main
   git add .
   git status                       # check: no .pem, .key or kubeconfig files listed
   git commit -m "Add Wisecow Docker, Kubernetes, CI/CD and health scripts"
   ```
4. **Connect and push:**
   ```bash
   git remote add origin https://github.com/sarathshankar452/accuknox-devops-assessment.git
   git push -u origin main
   ```
   GitHub no longer accepts account passwords here. When asked for a password, paste a **Personal Access Token** (GitHub > Settings > Developer settings > Personal access tokens, with `repo` and `workflow` scopes). Alternatively use SSH or `gh auth login`.
5. **Verify:** open `https://github.com/sarathshankar452/accuknox-devops-assessment`, check all files are there, then open the **Actions** tab to watch the first CI run. It fails until you add the secrets from section 4.

The task also says the original repo mentions access for GitHub user `nyrahul`. Your repo is public, so no extra access is needed.

## 7. Quick troubleshooting

| Symptom | Likely cause | Check |
|---------|--------------|-------|
| `ImagePullBackOff` / `ErrImagePull` | wrong image name/tag, private repo, no network | `kubectl -n wisecow describe pod <pod>` (Events section) |
| `CrashLoopBackOff` | container exits at start | `kubectl -n wisecow logs <pod> --previous` |
| Pod `Running` but not `Ready` | readiness probe failing | `kubectl -n wisecow describe pod <pod>` |
| Ingress has no ADDRESS | no ingress controller installed | `kubectl get pods -n ingress-nginx` |
| Certificate stays `False` | cert-manager cannot validate the domain | `kubectl -n wisecow describe certificate wisecow-tls` |

More commands are in `kubernetes/README.md`.
