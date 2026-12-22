FROM cm2network/steamcmd:latest

LABEL maintainer="GameDaemonDeck.com"
LABEL description="7 Days to Die Dedicated Server with Auto-Config"

# 26900 tcp/udp = game + Steam query, 26901-26902 udp = game traffic
# 8080 tcp = web dashboard, 8081 tcp = telnet (both off unless enabled in config)
EXPOSE 26900/tcp 26900/udp 26901/udp 26902/udp 8080/tcp 8081/tcp

USER root

# gosu lets the entrypoint fix bind-mount ownership as root and then drop to
# the unprivileged steam user for the actual server process.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends gosu procps; \
    rm -rf /var/lib/apt/lists/*; \
    gosu nobody true

# Internal directories that map to the host volumes
RUN mkdir -p /home/steam/7dtd /home/steam/.local/share/7DaysToDie/Saves && \
    chown -R steam:steam /home/steam/7dtd /home/steam/.local/share/7DaysToDie

COPY entrypoint.sh /home/steam/entrypoint.sh
# Strip any CR characters picked up from a Windows checkout - a CRLF shebang
# makes the kernel fail with "no such file or directory" at container start.
RUN sed -i 's/\r$//' /home/steam/entrypoint.sh && \
    chmod +x /home/steam/entrypoint.sh

WORKDIR /home/steam/7dtd

# Default environment (overridden by docker-compose.yml)
ENV SERVER_NAME="!GameDaemonDeck.com! 7 Days to Die" \
    SERVER_PASSWORD="" \
    MAX_PLAYERS="8" \
    ADMIN_STEAM_ID="" \
    PUID="1000" \
    PGID="1000"

# NOTE: starts as root on purpose. entrypoint.sh chowns the bind mounts and
# then re-execs itself as steam via gosu.
ENTRYPOINT ["/home/steam/entrypoint.sh"]
