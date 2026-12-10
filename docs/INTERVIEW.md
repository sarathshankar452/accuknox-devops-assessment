# Interview notes

## 60-second project explanation

"I took Accuknox's Wisecow app, a 46-line Bash web server that prints a cow saying a fortune, and made it production-style. I wrote a Dockerfile on a slim Debian base that installs only what the script needs, runs as a non-root user and uses tini as PID 1. I wrote Kubernetes manifests: a namespace, ConfigMap, a two-replica Deployment with resource limits, probes and a hardened security context, a ClusterIP Service and an Ingress. TLS is terminated at the Ingress with a certificate that cert-manager issues and renews, so no private key is ever in Git. A GitHub Actions CI workflow builds the image, smoke-tests it, and pushes it to Docker Hub tagged with the commit SHA and `latest`. A CD workflow then deploys that exact SHA to the cluster using a kubeconfig stored in GitHub Secrets, waits for the rollout and rolls back on failure. For Part 2 I wrote two Bash scripts, a system health monitor and an application health checker, and tested them against real failure cases."

## Things I learned from the source code (good to mention)

- The script uses `nc -lN`; `-N` exists only in OpenBSD netcat, so the image needs `netcat-openbsd`.
- On Debian `fortune` and `cowsay` live in `/usr/games`, which is not in PATH.
- `fortunes-min` is only a "Recommends" of `fortune-mod`, so `--no-install-recommends` would leave `fortune` with no data unless named explicitly.
- The server is single-threaded and plain HTTP, so TLS has to be added in front of it.
- It writes a named pipe in its working directory, so a read-only root filesystem needs a writable `emptyDir`.
- Honest limits: I did not build the image or run the pipelines in my preparation environment. I ran the script, both Bash tools and checked syntax. I would say that in an interview.

## 20 questions and answers

**1. What does the Wisecow app do and how?**
It's a Bash loop: `cat response | nc -lN 4499 | handleRequest`. netcat accepts one connection, the handler runs `fortune`, pipes it through `cowsay`, and writes an HTTP 200 response into a named pipe that `cat` feeds back to netcat.

**2. Why did you choose Debian slim instead of Alpine?**
The script needs OpenBSD-style `nc -N`, `fortune` and `cowsay`, and these are simple apt packages on Debian. Alpine is smaller, but busybox `nc` behaves differently, and I'd have to verify each tool. Debian slim is small enough and lower risk.

**3. What is `--no-install-recommends` and why do you use it?**
It stops apt installing optional packages, keeping the image small. The catch here is `fortunes-min` (the fortune data) is only a recommendation, so I install it explicitly.

**4. Why run as a non-root user?**
If an attacker breaks into the app, they'd have root inside the container, which makes escaping the container easier. UID 10001 limits damage. Kubernetes `runAsNonRoot` enforces it.

**5. What is tini and why use it?**
A tiny init process. As PID 1 a Bash script doesn't forward signals or reap child processes properly, so `docker stop` waits 10 seconds (Kubernetes 30) then kills it. tini forwards SIGTERM so it stops quickly.

**6. What does `.dockerignore` do?**
It keeps files out of the build context: `.git`, docs, manifests and any keys. It speeds up builds, keeps images small and prevents secrets leaking into layers.

**7. Difference between `CMD` and `ENTRYPOINT`?**
ENTRYPOINT is the fixed executable (`tini -g --`); CMD gives default arguments (the script path) that can be overridden at `docker run`.

**8. Why tag images with the commit SHA as well as `latest`?**
`latest` moves and is not reproducible. The SHA tag identifies exactly which code runs, makes rollbacks precise and means Kubernetes sees a changed image and rolls out. Deploying `latest` with an unchanged manifest wouldn't trigger a new rollout.

**9. How do you keep credentials out of the repo and pipeline logs?**
GitHub Secrets (`DOCKERHUB_TOKEN`, `KUBE_CONFIG`); Docker Hub access token instead of a password; `.gitignore` for keys and kubeconfigs; cert-manager creates the TLS secret in the cluster. GitHub masks secrets in logs, and pull requests do not get them.

**10. Explain Deployment vs Pod vs Service vs Ingress.**
A Pod is one running container group. A Deployment keeps N Pods running and handles rolling updates. A Service gives Pods a stable internal IP/DNS name and load-balances. An Ingress routes external HTTP(S) by host and path to Services, via an ingress controller.

**11. Requests vs limits?**
Requests are what the scheduler reserves (50m CPU, 64Mi); limits are the cap. Over the CPU limit the container is throttled; over the memory limit it is OOM-killed.

**12. Readiness vs liveness probes?**
Readiness decides whether a Pod receives traffic; failing it removes the Pod from the Service. Liveness decides whether the container is restarted. I made them gentle because Wisecow serves one request at a time.

**13. How does the rolling update work with `maxUnavailable: 0, maxSurge: 1`?**
Kubernetes starts one new Pod first, waits for it to be Ready, then terminates an old one. Capacity never drops during the deploy.

**14. How does TLS work in your setup?**
The Ingress holds a certificate and key in the Secret `wisecow-tls`. The browser does a TLS handshake with the ingress controller, which decrypts and forwards plain HTTP to the Service. cert-manager gets the certificate from Let's Encrypt (HTTP-01 challenge) and renews it automatically.

**15. What is the HTTP-01 challenge?**
Let's Encrypt asks to fetch a token from `http://<your-host>/.well-known/acme-challenge/...` to prove you control the domain. So port 80 must be reachable from the internet.

**16. Self-signed vs CA-signed certificate?**
Both encrypt. A CA-signed one is trusted by browsers because a known authority verified the domain; a self-signed one triggers warnings and is only for testing.

**17. A Pod is in `ImagePullBackOff`. What do you do?**
`kubectl describe pod` and read Events. Usually a wrong image name/tag, a typo in the username, a private repo without `imagePullSecrets`, or Docker Hub rate limits. I verify with `docker pull` using the same name.

**18. A Pod is in `CrashLoopBackOff`. What do you do?**
`kubectl logs --previous` to see why the last run died. Check the command, missing dependencies ("Install prerequisites."), file permissions, a failing liveness probe or an OOM kill (`describe` shows `OOMKilled`).

**19. How does your CD pipeline authenticate to Kubernetes, and how would you improve it?**
It uses a base64 kubeconfig in a GitHub Secret. Better: a namespace-scoped ServiceAccount with minimal RBAC, short-lived credentials via OIDC to the cloud provider (for EKS, an IAM role), or GitOps with Argo CD pulling changes so GitHub needs no cluster access at all.

**20. How would you roll back a bad release?**
`kubectl rollout undo deployment/wisecow -n wisecow` returns to the previous ReplicaSet. My CD workflow does this automatically when `rollout status` times out. Because every image has a SHA tag, I can also redeploy a known-good SHA.

## Bonus: questions about the scripts

**What is the difference between "used" and "available" memory?** Linux uses spare RAM as cache; `MemAvailable` estimates what applications can still get, so `(total - available) / total` is the real pressure measure.

**Why sample `/proc/stat` twice for CPU?** The counters are cumulative since boot, so a single read gives a long-term average. The difference over one second gives the current usage.

**Why return exit codes from the scripts?** So cron, CI or monitoring can act on the result without parsing text.
