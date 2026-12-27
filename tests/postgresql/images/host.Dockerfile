# A server with PostgreSQL, its local socket, sudo and the tools of the scripts
FROM postgres:18
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git jq openssl python3 sudo yq && rm -rf /var/lib/apt/lists/*
