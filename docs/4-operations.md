# Тема 35. Маркетплейс — управление трафиком, доставка и наблюдаемость

## 1. Управление трафиком через Istio

В dev и prod релиз `m35` использует [общий чарт](../deploy/market/). [Gateway](../deploy/market/templates/ingress.yaml) в `istio-ingress` выбирает шлюз ДЗ №3 по метке `istio: ingressgateway`. VirtualService в `market` направляет запросы с этого шлюза на `m35-market-api.market.svc.cluster.local:8080`. Обработчик забирает задания из PostgreSQL, прямых HTTP-вызовов между API и обработчиком нет.

PeerAuthentication выбирает оба приложения по `app.kubernetes.io/instance: m35`. Режим `STRICT` требует mTLS. Только порт метрик приложения `8081` допускает HTTP без клиентского сертификата (`PERMISSIVE`).

### MAPPING

По [CONTRACTS](2-architecture.md#часть-3---контракты-contracts) и [BUDGET](2-architecture.md#часть-5---бюджет-задержки) на каждой связи 2a–2l одна попытка. В третьем столбце указаны бюджет и таймаут попытки в мс, число попыток и пауза. При `attempts: 0` параметры повтора не нужны. Клиент тоже не повторяет запрос. Для записей ключ идемпотентности передаётся в `Idempotency-Key`.

| Связь | Операция и идемпотентность | Бюджет / таймаут / попытки / пауза | VirtualService / маршрут | timeout | retries |
|---|---|---|---|---|---|
| 2a | createDraft, да, по ключу | 650 / 650 / 1 / — | m35 / create-draft | 650ms | attempts: 0 |
| 2b | publishProduct, да, по ключу | 1000 / 1000 / 1 / — | m35 / publish-product | 1000ms | attempts: 0 |
| 2c | putCart, да, по ключу | 310 / 310 / 1 / — | m35 / put-cart | 310ms | attempts: 0 |
| 2d | quoteCheckout, да, чтение | 540 / 540 / 1 / — | m35 / quote-checkout | 540ms | attempts: 0 |
| 2e | createOrder, да, по ключу | 1150 / 1150 / 1 / — | m35 / create-order | 1150ms | attempts: 0 |
| 2f | getOrder, да, чтение | 350 / 350 / 1 / — | m35 / get-order | 350ms | attempts: 0 |
| 2g | searchProducts, да, чтение | 580 / 580 / 1 / — | m35 / search-products | 580ms | attempts: 0 |
| 2h | getProduct, да, чтение | 330 / 330 / 1 / — | m35 / get-product | 330ms | attempts: 0 |
| 2i | savePromotion, да, по ключу | 700 / 700 / 1 / — | m35 / save-promotion | 700ms | attempts: 0 |
| 2j | updateProduct, да, по ключу | 420 / 420 / 1 / — | m35 / update-product | 420ms | attempts: 0 |
| 2k | archiveProduct, да, по ключу | 410 / 410 / 1 / — | m35 / archive-product | 410ms | attempts: 0 |
| 2l | deleteProduct, да, по ключу | 410 / 410 / 1 / — | m35 / delete-product | 410ms | attempts: 0 |

За пределами mesh таймауты и повторы задают клиенты по контрактам ДЗ №2.

- Связь 1 — клиент M1 берёт общий таймаут операции из BUDGET. Связи 3 и 5 — SQL-клиенты API и обработчика. Для 3 и 5a/5c повторов нет, для 5b/5d после отката допустима повторная запись того же результата.
- Связь 4 — [настройки Redis-клиента](../deploy/market/values.yaml) задают по 20 мс на GET и SET выдачи и по 15 мс для карточки без повторов.
- Связи 6 и 7 — HTTPS-клиенты обработчика. В том же файле заданы 2 попытки по 400 мс для оплаты и 300 мс для доставки, пауза 50 мс. Повтор с тем же `orderId` допустим при обрыве, 429, 500, 502, 503 и 504.

### POOL

[DestinationRule](../deploy/market/templates/destination-rule.yaml) для API применяется на входном шлюзе. [Лимит активных запросов](https://istio.io/latest/docs/reference/config/networking/destination-rule/#ConnectionPoolSettings-HTTPSettings) на шлюз рассчитан по [параллелизму и числу реплик](3-platform.md#replicas). В prod это `36 * 512 / 12 = 1 536`, после потери зоны `24 * 512 / 8 = 1 536`. В dev по одной реплике API и шлюза, лимит 64.

| Поле | Значение | Влияние на запросы при нагрузке или отказе |
|---|---|---|
| `trafficPolicy.loadBalancer.simple` | `LEAST_REQUEST` | При равных весах Envoy предпочитает менее занятый под из выбранных кандидатов. |
| `trafficPolicy.connectionPool.http.http2MaxRequests` | dev 64, prod 1 536 | Ограничивает активные HTTP-запросы от одного шлюза к API. При переполнении возможен 503. |
| `trafficPolicy.outlierDetection.consecutive5xxErrors` | 5 | После пяти 5xx подряд Envoy временно исключает сбойный под с учётом лимита исключений. Базовое время — 30 с. |

## 2. Доставка через Argo CD

В [deploy/argocd](../deploy/argocd/) один AppProject `market` и два Application — `market-dev` и `market-prod`. Проект разрешает только репозиторий проекта, два адреса кластеров и пространства имён `market`, `istio-ingress`, `monitoring`. Разрешены только виды ресурсов из манифестов. Кластерных прав нет. Адреса условные, пространства имён уже созданы.

Оба окружения синхронизируются вручную с `homework-4`, без автоматического удаления ресурсов и исправления отклонений. Каждый Application использует два источника.

- `deploy/market` — Helm-релиз `m35` с `values-dev.yaml` или `values-prod.yaml`. Argo CD 3.3 [отслеживает ресурсы по аннотации](https://argo-cd.readthedocs.io/en/release-3.3/user-guide/resource_tracking/), чтобы сохранить метки релиза.
- `monitoring/` — рекурсивно применяются PodMonitor и PrometheusRule. ServiceMonitor поставляются с чартом.

В prod HPA управляет числом реплик API. Чарт опускает `spec.replicas`, а [Application prod](../deploy/argocd/prod.yaml) игнорирует `/spec/replicas` только у Deployment `market/m35-market-api`. `RespectIgnoreDifferences=true` сохраняет это значение и при синхронизации.

## 3. Сбор метрик

### SCRAPE

Prometheus выбирает [ServiceMonitor](../deploy/market/templates/service.yaml), [PodMonitor](../monitoring/scrape/) и PrometheusRule по метке `release: monitoring` во всех пространствах имён. В таблице `instance` и `name` означают метки `app.kubernetes.io/instance` и `app.kubernetes.io/name`.

| Источник | Вид и имя ресурса сбора | Селектор | Порт | Путь | interval |
|---|---|---|---|---|---|
| Входной шлюз | PodMonitor `market-gateway` | `istio-ingress`, `istio=ingressgateway` | http-envoy-prom (15090) | /stats/prometheus | 30s |
| API | ServiceMonitor `m35-market-api` | `market`, `instance=m35`, `name=market-api` | http-metrics (8081) | /metrics | 30s |
| Обработчик | ServiceMonitor `m35-order-worker` | `market`, `instance=m35`, `name=order-worker` | http-metrics (8081) | /metrics | 30s |
| Прокси API | PodMonitor `market-proxies` | `market`, `instance=m35` | http-envoy-prom (15090) | /stats/prometheus | 30s |
| Прокси обработчика | PodMonitor `market-proxies` | `market`, `instance=m35` | http-envoy-prom (15090) | /stats/prometheus | 30s |

ServiceMonitor находит Service по меткам. На 8081 доступен HTTP по исключению из строгого mTLS. PodMonitor выбирает поды и опрашивает [порт Envoy](https://istio.io/latest/docs/ops/integrations/prometheus/) напрямую. Порт 15090 обслуживает сам прокси. Отдельное исключение в PeerAuthentication ему не требуется. На порту 15020 объединённые метрики не собираются. В короткое окно `rate` попадает `300 / 30 = 10` измерений при минимуме 4.

## 4. Показатели доступности и задержки

Для [сценария S3](1-requirements.md#сценарии) выбрана операция `1h getProduct`. [Telemetry](../deploy/market/templates/telemetry.yaml) на шлюзе присваивает запросам `GET /v1/products/{productId}` метку `scenario="get-product"`. Идентификаторы товаров в метки не попадают.

Вместо клиентских метрик и журнала Envoy из [METRICS](2-architecture.md#часть-7---метрики-и-их-источники-metrics) используются [метрики шлюза](https://istio.io/latest/docs/reference/config/metrics/) с `reporter="source"` и выбранной меткой сценария. Измерение охватывает участок от приёма запроса на шлюзе до ответа. Сетевую задержку до клиента и запросы, не дошедшие до шлюза, оно не учитывает.

- Доступность — доля штатных ответов 200 и 404 без обрыва и таймаута по `istio_requests_total`. Из обеих выборок исключены невалидные запросы с кодами 400, 401 и 403. Отказ по лимиту 429 расходует бюджет доступности.
- Задержка — доля ответов не дольше 500 мс по `istio_request_duration_milliseconds_bucket`. Числитель берётся из бакета 500 мс без обрывов и таймаутов, знаменатель — из `+Inf`. Граница 500 мс входит в [стандартные бакеты Envoy](https://www.envoyproxy.io/docs/envoy/latest/api-v3/config/metrics/v3/stats.proto#config-metrics-v3-histogrambucketsettings), менять их не требуется.

### SLI

Общую цель доступности из [SLO ДЗ №2](2-architecture.md#часть-6---slo-и-бюджет-ошибок) применяем к трафику карточки. За расчётные 30 дней получаем `346 400 000 * 30 = 10 392 000 000` запросов. Допустимое число плохих событий равно объёму запросов за месяц, умноженному на долю ошибок.

| НФТ из ДЗ №1 | SLO и окно | Бюджет ошибок за 30 дней | Ряд и файл правил | Бакет | Алерт | Окна и порог алерта | severity |
|---|---|---|---|---|---|---|---|
| [Доступность API](1-requirements.md#доступность) ≥ 99,95% | ≥ 99,95% за календарный месяц | 0,05% = 5 196 000 | `market_card:availability:month` в [monitoring/rules/market.yaml](../monitoring/rules/market.yaml) | — | CardAvailabilityFastBurn | 1 ч и 5 мин, > 14,4 раза | page |
| [Просмотр карточки](1-requirements.md#latency), p99 ≤ 500 мс | ≥ 99% ответов за ≤ 500 мс, календарный месяц | 1% = 103 920 000 | `market_card:within_500ms:month` в [monitoring/rules/market.yaml](../monitoring/rules/market.yaml) | 500 мс | CardLatencyFastBurn | 1 ч и 5 мин, > 14,4 раза | page |

`market_card:events:day` хранит приросты счётчиков за завершённые сутки по МСК. [Шаг подзапроса](https://prometheus.io/blog/2019/01/28/subquery-support/) 1d выравнивает границы по UTC, `offset 3h` переносит их на полночь МСК. Первого числа `market_card:events:month` суммирует суточные значения по метке месяца. Из последних 31 суток берётся только предыдущий месяц, если бакет `+Inf` содержит точку за каждые сутки (28–31 день). Оба SLI делят суммы событий за месяц. При неполном наборе суток или нулевом знаменателе результат не публикуется.

В [prod](../infra/platform/monitoring-values-prod.yaml) срок хранения увеличен с 15 до 32 дней. Для оценки на одну реплику принимаем 300 тыс. активных рядов с учётом прокси, интервал 30 с и [2 байта на отсчёт](https://prometheus.io/docs/prometheus/latest/storage/). За 32 дня получаем `300 000 / 30 * 86 400 * 32 * 2 ≈ 55,3 ГБ`. С запасом 30% на индексы и служебные данные это 71,9 ГБ при `retentionSize: 85GB`. На томе 100 ГиБ остаётся место под WAL и текущий блок. В dev остаётся 2 дня, там проверяются короткие окна.

## 5. Оповещения о расходовании бюджета ошибок

Для каждого SLO [правило](../monitoring/rules/market.yaml) сравнивает долю плохих событий по `rate` за 1 час и за 5 минут с одним порогом. Множитель `14,4 = 0,02 * 30 * 24` соответствует расходу 2% месячного бюджета за час при равномерном трафике. Пороги составляют `14,4 * 0,05% = 0,72%` ошибок доступности и `14,4 * 1% = 14,4%` нарушений задержки. Оператор `and` требует одновременного превышения в обоих окнах.

Argo CD доставляет `PrometheusRule market-card` в `monitoring`. Prometheus Operator выбирает его по метке `release: monitoring` и подключает обе группы правил к Prometheus. В сообщении каждого алерта указаны сценарий, показатель и порог.

## 6. Локальная проверка

Запуск из корня репозитория без кластера и облачных ключей.

```bash
bash scripts/check.sh
```

Нужны Bash, curl, tar, shasum, Python 3.13.5 с PyYAML 6.0.2 и доступ к реестрам, чартам и схемам. [Скрипт](../scripts/check.sh) выполняет проверки в следующем порядке.

1. Terraform 1.12.2 проверяет формат, выполняет `init -backend=false` и `validate` в `infra/terraform` и `infra/platform`. Версии провайдеров — Yandex 0.264.0 и Helm 3.1.1.
2. Helm 3.19.0 рендерит base, istiod и gateway из Istio 1.29.2 и kube-prometheus-stack 82.4.0 с `--include-crds` для мониторинга. Для dev и prod проверяются значения платформы, CRD, оператор, Prometheus и селектор шлюза. Для релиза `m35` выполняются `helm lint --strict` и `helm template` с файлом значений окружения.
3. kubeconform 0.7.0 в режиме `-strict` проверяет манифесты приложений, Argo CD и мониторинга по [схемам Kubernetes 1.34.0](https://github.com/yannh/kubernetes-json-schema/tree/master/v1.34.0-standalone-strict). [Схемы расширений](../scripts/check.py) извлекаются из CRD указанных версий Istio, kube-prometheus-stack и [Argo CD 3.3.2](https://github.com/argoproj/argo-cd/tree/v3.3.2/manifests/crds).
4. Скрипт извлекает `spec` каждого PrometheusRule. `promtool check rules` версии 3.9.1 проверяет все правила записи и оповещения.
