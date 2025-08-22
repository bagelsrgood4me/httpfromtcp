# syntax=docker/dockerfile:1

FROM python:3.12-slim-bookworm

# System deps (tzdata optional), then Python deps
RUN apt-get update \
    && apt-get install -y --no-install-recommends tzdata ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Flask & cryptography wheels (no compiler needed on this image)
RUN pip install --no-cache-dir Flask cryptography

WORKDIR /app
COPY app.py /app/app.py

ENV ADDR=:8443
EXPOSE 8443

CMD ["python", "/app/app.py"]
