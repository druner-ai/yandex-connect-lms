# Test-bed LMS 9.0.3 (matches Daphile's bundled LMS 9.0.3 git91f363b closely)
FROM ubuntu:24.04

RUN apt-get update && apt-get install -y --no-install-recommends \
        perl ca-certificates tzdata libio-socket-ssl-perl \
    && rm -rf /var/lib/apt/lists/*

ADD lyrionmusicserver-9.0.3.tgz /opt/

RUN useradd -m -u 1499 lms

EXPOSE 3483 3483/udp 9000 9090

CMD ["/usr/bin/perl", "/opt/lyrionmusicserver-9.0.3/slimserver.pl", \
     "--cachedir", "/config/cache", "--prefsdir", "/config/prefs", \
     "--logdir", "/config/logs", "--user", "lms", "--pidfile", "/config/lms.pid", \
     "--streamaddr", "127.0.0.1"]
