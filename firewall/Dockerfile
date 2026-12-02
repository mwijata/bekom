FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /srv
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY fw ./fw
RUN useradd --system --uid 10001 fw \
 && mkdir -p /var/log/bekom-fw \
 && chown fw /var/log/bekom-fw
USER fw

EXPOSE 8080
HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=3 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/fw/health', timeout=4)" || exit 1

CMD ["uvicorn", "fw.main:app", "--host", "0.0.0.0", "--port", "8080", "--no-access-log"]