# curl and python3 are OneGate's. procps has pgrep, by which the gate finds the app of a simulator; its own test runs
# on every system.
FROM swift:6.4.3-trixie
RUN apt-get update -q && apt-get install -qy --no-install-recommends curl procps python3 && rm -rf /var/lib/apt/lists/*
