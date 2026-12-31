FROM debian:bookworm-slim
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends coturn python3 ca-certificates qrencode \
    && rm -rf /var/lib/apt/lists/* && install -d -o 10001 -g 10001 -m 0700 /relay
COPY node.py /node.py
USER 10001:10001
ENTRYPOINT ["python3","-B","/node.py"]
CMD ["serve"]
