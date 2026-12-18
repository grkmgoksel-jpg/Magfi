FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
EXPOSE 8000
# WEB_CONCURRENCY: işçi süreci sayısı (çekirdek sayısı kadar önerilir). Arka plan işleri yalnız birinde çalışır.
ENV WEB_CONCURRENCY=2
HEALTHCHECK --interval=15s --timeout=3s --start-period=60s --retries=3 \
  CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/saglik', timeout=2).status == 200 else 1)"
CMD ["sh", "-c", "python scripts/setup_db.py --demo && exec uvicorn app.main:app --host 0.0.0.0 --port 8000 --workers ${WEB_CONCURRENCY} --timeout-keep-alive 5"]
