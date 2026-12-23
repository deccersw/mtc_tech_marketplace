CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public;
CREATE SCHEMA market;
SET search_path = market, pg_temp;
CREATE TABLE merchant_profile (
    tenant_id uuid, seller_id uuid, display_name text NOT NULL, PRIMARY KEY (tenant_id, seller_id));
CREATE TABLE buyer_profile (
    tenant_id uuid, buyer_id uuid, groups text[], payment_methods text[], PRIMARY KEY (tenant_id, buyer_id));
CREATE TABLE delivery_slot (
    tenant_id uuid, carrier text, method text, starts_at timestamptz, ends_at timestamptz, fee bigint NOT NULL,
    PRIMARY KEY (tenant_id, carrier, method, starts_at, ends_at));
CREATE TABLE product (
    tenant_id uuid, id uuid DEFAULT gen_random_uuid(), seller_id uuid NOT NULL,
    status text DEFAULT 'draft', version bigint DEFAULT 1, created_at timestamptz DEFAULT now(),
    data jsonb NOT NULL, stock int NOT NULL DEFAULT 0, reserved int NOT NULL DEFAULT 0,
    price bigint GENERATED ALWAYS AS ((data->>'priceKopecks')::bigint) STORED,
    CHECK (stock >= reserved AND reserved >= 0), PRIMARY KEY (tenant_id, id),
    FOREIGN KEY (tenant_id, seller_id) REFERENCES merchant_profile);
CREATE INDEX product_latest ON product(tenant_id, created_at DESC, id) WHERE status = 'published';
CREATE INDEX product_price ON product(tenant_id, price, id) WHERE status = 'published';
CREATE INDEX product_title_trgm ON product
    USING gin ((data->>'title') public.gin_trgm_ops) WHERE status = 'published';
CREATE INDEX product_description_trgm ON product
    USING gin ((data->>'description') public.gin_trgm_ops) WHERE status = 'published';
CREATE TABLE cart (
    tenant_id uuid, buyer_id uuid, version bigint DEFAULT 0, items jsonb DEFAULT '[]',
    updated_at timestamptz DEFAULT now(), PRIMARY KEY (tenant_id, buyer_id));
CREATE TABLE promotion (
    tenant_id uuid, id uuid, version bigint DEFAULT 1, data jsonb NOT NULL,
    starts_at timestamptz, ends_at timestamptz CHECK (ends_at > starts_at), PRIMARY KEY (tenant_id, id));
CREATE INDEX promotion_active ON promotion(tenant_id, ends_at, starts_at);
CREATE TABLE customer_order (
    id uuid PRIMARY KEY, tenant_id uuid NOT NULL, buyer_id uuid NOT NULL, status text DEFAULT 'pending',
    quote jsonb NOT NULL, payment_method_ref text NOT NULL, receipt jsonb, booking_id text,
    created_at timestamptz DEFAULT now());
CREATE TABLE request_key (
    tenant_id uuid, actor_id uuid, operation text, idem_key uuid, digest text NOT NULL,
    response jsonb, created_at timestamptz DEFAULT now(), PRIMARY KEY (tenant_id, actor_id, operation, idem_key));
CREATE INDEX request_key_age ON request_key(created_at);
CREATE TABLE outbox (
    job_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), kind text NOT NULL,
    order_id uuid NOT NULL REFERENCES customer_order,
    state text DEFAULT 'ready', fence bigint DEFAULT 0, next_at timestamptz DEFAULT now(),
    first_attempt timestamptz, finished_at timestamptz, last_error text, UNIQUE (kind, order_id));
CREATE INDEX outbox_due ON outbox(kind, next_at, job_id) WHERE state IN ('ready', 'leased');

INSERT INTO request_key(tenant_id, actor_id, operation, idem_key, digest)
VALUES (:'tenant', :'actor', :'operation', :'key', :'digest_hex') ON CONFLICT DO NOTHING;
SELECT digest, response FROM request_key
WHERE (tenant_id, actor_id, operation, idem_key) = (:'tenant', :'actor', :'operation', :'key') FOR UPDATE;
UPDATE request_key SET response = :'response'::jsonb
WHERE (tenant_id, actor_id, operation, idem_key) = (:'tenant', :'actor', :'operation', :'key');

-- 3a, S1: q_create_draft
INSERT INTO product(tenant_id, seller_id, data, stock)
VALUES (:'tenant', :'actor', :'data', :'stock')
RETURNING id, version, status;
-- 3b, S1: q_publish_product
-- 3j-3l, S5: q_update_product, q_archive_product, q_delete_product
-- API проверяет переход статуса и передает полную карточку после правок.
SELECT data, stock, status FROM product
WHERE (tenant_id, seller_id, id) = (:'tenant', :'actor', :'product') AND version = :'version';
UPDATE product
SET data = :'data', stock = :'stock', status = :'status', version = version + 1
WHERE (tenant_id, seller_id, id) = (:'tenant', :'actor', :'product')
  AND version = :'version' AND status <> 'deleted'
RETURNING id, version, status;

-- 3c, S2: q_put_cart
INSERT INTO cart(tenant_id, buyer_id) VALUES (:'tenant', :'actor') ON CONFLICT DO NOTHING;
SELECT id FROM product WHERE tenant_id = :'tenant' AND status = 'published' AND id = ANY(:'ids'::uuid[]);
UPDATE cart SET items = :'items', version = version + 1, updated_at = now()
WHERE (tenant_id, buyer_id) = (:'tenant', :'actor') AND version = :'version' RETURNING version, items;
-- 3d, S2: q_quote_checkout
SELECT items FROM cart WHERE (tenant_id, buyer_id) = (:'tenant', :'actor') AND version = :'version';
SELECT id, price, stock - reserved AS available, data->'category' AS category, data->'logistics' AS logistics
FROM product WHERE tenant_id = :'tenant' AND status = 'published' AND id = ANY(:'ids'::uuid[]);
SELECT groups FROM buyer_profile WHERE (tenant_id, buyer_id) = (:'tenant', :'actor');
SELECT id, data FROM promotion WHERE tenant_id = :'tenant' AND starts_at <= now() AND ends_at > now()
ORDER BY starts_at DESC, id; -- Для главной в 3g берем первую акцию.
SELECT fee FROM delivery_slot WHERE tenant_id = :'tenant' AND carrier = :'carrier' AND method = :'method'
  AND starts_at = :'start' AND ends_at = :'end' AND starts_at > now();
-- 3e, S2: q_create_order
-- В SERIALIZABLE повторяем 3d. При расхождении цены или нехватке товара отменяем заказ.
UPDATE product SET reserved = reserved + :'qty'::int
WHERE tenant_id = :'tenant' AND id = :'product' AND status = 'published'
  AND :'qty'::int BETWEEN 1 AND stock - reserved RETURNING id;
INSERT INTO customer_order(id, tenant_id, buyer_id, quote, payment_method_ref)
SELECT :'order_id', tenant_id, buyer_id, :'quote'::jsonb, :'method_ref' FROM buyer_profile
WHERE (tenant_id, buyer_id) = (:'tenant', :'actor') AND :'method_ref' = ANY(payment_methods)
RETURNING id, status;
UPDATE cart SET version = version + 1, updated_at = now(), items = :'remaining_items'
WHERE (tenant_id, buyer_id) = (:'tenant', :'actor') AND version = :'version' RETURNING version;
INSERT INTO outbox(kind, order_id) VALUES ('charge', :'order_id');
-- 3f, S2: q_get_order
SELECT id, status, quote, receipt, booking_id FROM customer_order
WHERE (tenant_id, buyer_id, id) = (:'tenant', :'actor', :'order_id');

-- 3g, S3: q_search_products
-- Без поисковой строки передаем пустой pattern, иначе шаблон для поиска подстроки.
SELECT id, seller_id, data->>'title' AS title, price, stock > reserved AS available
FROM product
WHERE tenant_id = :'tenant' AND status = 'published'
  AND (:'pattern' = '' OR data->>'title' ILIKE :'pattern' OR data->>'description' ILIKE :'pattern')
  AND (:'category' = '' OR data->>'category' = :'category')
  AND (:'available' = '' OR (stock > reserved) = NULLIF(:'available', '')::boolean)
  AND price BETWEEN :'min_price' AND :'max_price'
ORDER BY CASE WHEN :'sort' = 'price_asc' THEN price END,
         CASE WHEN :'sort' = 'price_desc' THEN price END DESC,
         CASE WHEN :'sort' = 'newest' THEN created_at END DESC, id
LIMIT :'page_size'::int + 1 OFFSET :'offset';

-- 3h, S3: q_get_product
SELECT id, seller_id, display_name, data, stock > reserved AS available
FROM product JOIN merchant_profile USING(tenant_id, seller_id)
WHERE tenant_id = :'tenant' AND id = :'product' AND status = 'published';
-- 3i, S4: q_save_promotion
-- Для новой акции версия равна 0. Для существующей выполняем UPDATE.
INSERT INTO promotion(tenant_id, id, data, starts_at, ends_at)
VALUES (:'tenant', :'promo', :'data', :'start', :'end') RETURNING id, version;
UPDATE promotion SET data = :'data', starts_at = :'start', ends_at = :'end', version = version + 1
WHERE tenant_id = :'tenant' AND id = :'promo' AND version = :'version' RETURNING id, version;

-- 5a, 5c, S2: q_claim_payments (charge), q_claim_deliveries (book)
SELECT job_id, order_id, first_attempt, quote, payment_method_ref
FROM outbox JOIN customer_order ON order_id = id
WHERE kind = :'kind' AND state IN ('ready', 'leased') AND next_at <= now()
ORDER BY next_at, job_id LIMIT 8 FOR UPDATE OF outbox SKIP LOCKED;
-- Аренда в той же транзакции. Через 24 часа передаем на ручную проверку.
UPDATE outbox SET state = 'leased', fence = fence + 1, first_attempt = coalesce(first_attempt, now()),
    next_at = now()+interval '30 seconds'
WHERE job_id = :'job' RETURNING fence, next_at;
-- 5b, 5d, S2: q_record_payment (charge), q_record_delivery (book)
UPDATE outbox SET state = :'state', next_at = :'next_at', last_error = :'error',
    finished_at = CASE WHEN :'state'<>'ready' THEN now() END
WHERE job_id = :'job' AND order_id = :'order_id' AND kind = :'kind' AND fence = :'fence'
  AND state = 'leased' AND next_at>clock_timestamp() RETURNING order_id;
-- При временной ошибке сохраняем только ready и время повтора с учетом Retry-After.
UPDATE customer_order SET status = :'outcome',
    receipt = CASE WHEN :'outcome' = 'paid' THEN :'result'::jsonb-'orderId' ELSE receipt END,
    booking_id = CASE WHEN :'outcome' = 'confirmed' THEN :'result'::jsonb->>'bookingId' ELSE booking_id END
WHERE id = :'order_id' AND (
    (:'kind' = 'charge' AND status = 'pending' AND :'outcome' IN ('paid', 'payment_failed', 'manual_review'))
   OR (:'kind' = 'book' AND status = 'paid' AND :'outcome' IN ('confirmed', 'manual_review')))
RETURNING tenant_id, quote;
UPDATE product SET reserved = reserved - :'qty'::int,
    stock = stock - CASE WHEN :'outcome' = 'paid' THEN :'qty'::int ELSE 0 END,
    version = version + CASE WHEN :'outcome' = 'paid' THEN 1 ELSE 0 END
WHERE tenant_id = :'tenant' AND id = :'product' AND :'outcome' IN ('paid', 'payment_failed')
RETURNING id;
INSERT INTO outbox(kind, order_id) SELECT 'book', :'order_id' WHERE :'outcome' = 'paid';
