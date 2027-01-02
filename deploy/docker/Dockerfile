# 릴레이와 웹앱 코드는 각 저장소의 main에서 받는다(docker-compose.yml의 additional_contexts).
FROM python:3.12-slim AS relay
WORKDIR /app
COPY --from=relay-src requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY --from=relay-src *.py ./
VOLUME ["/data"]
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]

FROM nginx:1.27-alpine AS web-files
COPY --from=web-src . /src
RUN mkdir /site && cd /src \
    && cp *.html *.js *.css *.svg *.png *.jpg *.webmanifest /site/ \
    && if [ -d js ]; then cp -R js /site/; fi

FROM nginx:1.27-alpine AS web
COPY --from=web-files /site/ /usr/share/nginx/html/
COPY nginx.conf /etc/nginx/conf.d/default.conf
