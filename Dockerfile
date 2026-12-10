# syntax=docker/dockerfile:1

# 1. Small, official base image. Pinned to a release name so builds are repeatable.
FROM debian:bookworm-slim

# 2. Install everything wisecow.sh needs, and nothing else.
#    - bash              : the script uses bash features
#    - netcat-openbsd    : the script runs "nc -lN"; the -N flag only exists in the OpenBSD netcat
#    - fortune-mod       : the "fortune" command
#    - fortunes-min      : the fortune text files (only a "Recommends" of fortune-mod, so it MUST be named here)
#    - cowsay            : draws the cow
#    - tini              : tiny init process so Ctrl+C / "docker stop" / Kubernetes shutdown work quickly
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        bash netcat-openbsd fortune-mod fortunes-min cowsay tini \
 && rm -rf /var/lib/apt/lists/*

# 3. On Debian, fortune and cowsay are installed in /usr/games, which is not in PATH by default.
ENV PATH="/usr/games:${PATH}" \
    SRVPORT=4499

# 4. Create a non-root user (UID/GID 10001). Containers should not run as root.
RUN groupadd --gid 10001 wisecow \
 && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin wisecow

# 5. Put the script in a root-owned, read-only location.
COPY --chmod=0755 wisecow.sh /opt/wisecow/wisecow.sh

# 6. The script creates a named pipe called "response" in its current directory,
#    so it needs a writable working directory. /work is owned by the non-root user.
RUN mkdir /work && chown 10001:10001 /work
WORKDIR /work

# 7. Run as the non-root user from here on.
USER 10001:10001

# 8. Documentation only: the app listens on 4499 (SRVPORT in wisecow.sh).
EXPOSE 4499

# 9. tini is PID 1 and forwards signals to the script (-g = to the whole process group, so "nc" stops too).
ENTRYPOINT ["tini", "-g", "--"]
CMD ["/opt/wisecow/wisecow.sh"]
