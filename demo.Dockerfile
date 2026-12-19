# 演示 Mac（App Store 审核与试用）：Linux 版 tether 以演示模式运行，不执行任何真实程序
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/* \
 && useradd -m -u 1000 demo
COPY agent/dist/tether-linux-x64 /usr/local/bin/tether
USER demo
ENV TETHER_HOME=/home/demo/.tether
CMD ["tether", "daemon"]
