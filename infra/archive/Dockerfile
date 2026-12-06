# Monthly raw-archive job (see README.md in this directory).
#
# Build:
#   docker build -t raw-archiver:$TAG -f infra/archive/Dockerfile infra/archive/
FROM python:3.11-slim

WORKDIR /workspace

COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

COPY archive_month.py restore_month.py ./

ENV PYTHONUNBUFFERED=1

ENTRYPOINT ["python", "/workspace/archive_month.py"]
