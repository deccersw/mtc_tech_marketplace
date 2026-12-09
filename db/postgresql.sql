-- PostgreSQL 16+, новая пустая БД. PREPARE в конце — полный контракт обращений.
-- На вызов драйвер посылает одну параметризованную команду и получает один ответ.
-- Каждый вызов выполняется в своей транзакции READ COMMITTED. Сеть и внешние
-- провайдеры в транзакции не используются. Авторизация ролей и проверка OpenAPI
-- на стороне market-api; tenant_id, actor_id приходят из проверенного контекста.
-- Коды P0404/P0409/P0422: отсутствует или чужой ресурс / конфликт / ошибка данных.
CREATE SCHEMA market;
-- Пул market-api и order-worker выполняет тот же SET при открытии каждого соединения
-- перед подготовкой запросов. Право CREATE в market принадлежит только владельцу схемы;
-- pg_catalog проверяется первым (неявно), временная схема указана явно последней.
SET search_path = market, pg_temp;

CREATE TABLE merchant_profile (
    tenant_id uuid, seller_id uuid, display_name text NOT NULL,
    PRIMARY KEY (tenant_id, seller_id)
);
CREATE TABLE buyer_group (
    tenant_id uuid, buyer_id uuid, group_name text, PRIMARY KEY (tenant_id, buyer_id, group_name)
);
-- Доверенный справочник привязанных платёжных токенов, без карточных реквизитов.
CREATE TABLE buyer_payment_method (
    tenant_id uuid, buyer_id uuid, method_ref text, PRIMARY KEY (tenant_id,buyer_id,method_ref)
);
-- Локальная копия согласованных с перевозчиком тарифов/слотов; расписание ведётся до checkout.
CREATE TABLE delivery_slot (
    tenant_id uuid, carrier text, method text CHECK (method IN ('courier','pickup')),
    starts_at timestamptz, ends_at timestamptz CHECK (ends_at > starts_at),
    fee bigint NOT NULL CHECK (fee >= 0), PRIMARY KEY (tenant_id,carrier,method,starts_at,ends_at)
);
CREATE TABLE product (
    tenant_id uuid, id uuid DEFAULT gen_random_uuid(), seller_id uuid NOT NULL,
    version bigint NOT NULL DEFAULT 1, status text NOT NULL DEFAULT 'draft'
        CHECK (status IN ('draft','published','archived','deleted')),
    created_at timestamptz NOT NULL DEFAULT now(), title text NOT NULL,
    description text, category text, attributes jsonb, logistics jsonb,
    photo_type text, photo bytea, price bigint CHECK (price >= 0),
    stock integer NOT NULL DEFAULT 0, reserved integer NOT NULL DEFAULT 0,
    CHECK (stock >= reserved AND reserved >= 0), PRIMARY KEY (tenant_id,id),
    FOREIGN KEY (tenant_id,seller_id) REFERENCES merchant_profile
);
CREATE INDEX product_latest ON product (tenant_id,created_at DESC,id) WHERE status='published';
CREATE INDEX product_price ON product (tenant_id,price,id) WHERE status='published';
CREATE INDEX product_category_price ON product (tenant_id,category,price,id) WHERE status='published';
CREATE INDEX product_words ON product USING gin (to_tsvector('simple',title || ' ' || coalesce(description,''))) WHERE status='published';
CREATE TABLE cart (
    tenant_id uuid, buyer_id uuid, version bigint NOT NULL, items jsonb NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (tenant_id,buyer_id)
);
CREATE TABLE promotion (
    tenant_id uuid, id uuid, version bigint NOT NULL, name text NOT NULL,
    starts_at timestamptz NOT NULL, ends_at timestamptz NOT NULL CHECK (ends_at>starts_at),
    categories text[] NOT NULL, customer_groups text[] NOT NULL,
    minimum_cart bigint NOT NULL CHECK (minimum_cart>=0), discount integer NOT NULL CHECK (discount BETWEEN 1 AND 100),
    poster_type text NOT NULL, poster bytea NOT NULL, landing_text text NOT NULL,
    offer_type text NOT NULL, offer bytea NOT NULL, PRIMARY KEY (tenant_id,id)
);
CREATE INDEX promotion_active ON promotion (tenant_id,ends_at,starts_at);
CREATE TABLE customer_order (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid NOT NULL, buyer_id uuid NOT NULL,
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','paid','confirmed','payment_failed','manual_review')),
    quote jsonb NOT NULL, payment_method_ref text NOT NULL, payment_id text, receipt_ref text,
    paid_amount bigint CHECK (paid_amount>=0), booking_id text, created_at timestamptz NOT NULL DEFAULT now(),
    CHECK ((payment_id IS NULL) = (receipt_ref IS NULL) AND (payment_id IS NULL) = (paid_amount IS NULL))
);
-- Неизменные строки и цены заказа хранятся в quote.lines; снимок не зависит от жизни карточки.
CREATE TABLE request_key (
    tenant_id uuid, actor_id uuid, operation text, idem_key uuid, digest bytea NOT NULL,
    response jsonb, created_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (tenant_id,actor_id,operation,idem_key)
);
CREATE INDEX request_key_age ON request_key (created_at);
-- Чистка ключей допускается спустя 7 суток. Хеш покрывает также адресованный ресурс.
-- Нет незавершённых «захватов» после сбоя: регистрация, бизнес-запись и результат в одной транзакции.
CREATE FUNCTION begin_request(t uuid,a uuid,op text,k uuid,input jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE old request_key; h bytea := sha256(convert_to(input::text,'UTF8'));
BEGIN
    INSERT INTO request_key(tenant_id,actor_id,operation,idem_key,digest) VALUES(t,a,op,k,h)
        ON CONFLICT DO NOTHING;
    SELECT * INTO STRICT old FROM request_key WHERE (tenant_id,actor_id,operation,idem_key)=(t,a,op,k) FOR UPDATE;
    IF old.digest <> h THEN RAISE EXCEPTION 'Idempotency-Key reused' USING ERRCODE='P0409'; END IF;
    RETURN old.response;
END $$;
CREATE FUNCTION end_request(t uuid,a uuid,op text,k uuid,value jsonb) RETURNS jsonb LANGUAGE sql AS $$
    UPDATE request_key SET response=value WHERE (tenant_id,actor_id,operation,idem_key)=(t,a,op,k) RETURNING response
$$;
-- Версия/состав входят в DETAIL только после проверки tenant+владельца или роли сотрудника.
-- Адаптер отображает эту ошибку на HTTP 409, code=version_conflict, добавляя поля DETAIL в тело.
CREATE FUNCTION version_conflict(current_version bigint,current_items jsonb DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'version_conflict' USING ERRCODE='P0409',
        DETAIL=jsonb_strip_nulls(jsonb_build_object('currentVersion',coalesce(current_version,0),'currentItems',current_items))::text;
END $$;
CREATE FUNCTION strings(value jsonb) RETURNS text[] LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY(SELECT jsonb_array_elements_text(value))
$$;

-- S1, S5. Изменяемые поля поступают после проверки схемы PATCH/POST.
CREATE FUNCTION change_product(t uuid,a uuid,k uuid,op text,pid uuid,body jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE p product; outval jsonb; changed jsonb;
BEGIN
    outval := begin_request(t,a,op,k,jsonb_build_array(pid,body));
    IF outval IS NOT NULL THEN RETURN outval; END IF;
    IF op='createDraft' THEN
        INSERT INTO product(tenant_id,seller_id,title) VALUES(t,a,body->>'title') RETURNING * INTO p;
        changed := body;
    ELSE
        SELECT * INTO p FROM product WHERE tenant_id=t AND id=pid AND seller_id=a AND status<>'deleted' FOR UPDATE;
        IF NOT FOUND THEN RAISE EXCEPTION 'product missing' USING ERRCODE='P0404'; END IF;
        IF p.version IS DISTINCT FROM (body->>'expectedVersion')::bigint THEN PERFORM version_conflict(p.version); END IF;
        p.version := p.version+1;
        changed := CASE WHEN op='publishProduct' THEN body ELSE coalesce(body->'changes','{}') END;
    END IF;
    IF op IN ('createDraft','publishProduct','updateProduct') THEN
        p.title := coalesce(changed->>'title',p.title); p.description := coalesce(changed->>'description',p.description);
        p.category := coalesce(changed->>'category',p.category); p.attributes := coalesce(changed->'attributes',p.attributes);
        p.logistics := coalesce(changed->'logistics',p.logistics); p.price := coalesce((changed->>'priceKopecks')::bigint,p.price);
        p.stock := coalesce((changed->>'stock')::int,p.stock);
        IF p.stock<p.reserved THEN RAISE EXCEPTION 'stock is reserved' USING ERRCODE='P0409'; END IF;
        IF changed ? 'photo' THEN p.photo_type := changed#>>'{photo,mediaType}'; p.photo := decode(changed#>>'{photo,data}','base64'); END IF;
    END IF;
    IF op='publishProduct' THEN
        IF p.status NOT IN ('draft','archived') THEN RAISE EXCEPTION 'state conflict' USING ERRCODE='P0409'; END IF;
        IF NOT body ?& ARRAY['title','description','category','attributes','logistics','photo','priceKopecks','stock'] OR p.description IS NULL OR p.category IS NULL OR p.attributes IS NULL OR p.logistics IS NULL OR p.photo IS NULL OR p.price IS NULL
        THEN RAISE EXCEPTION 'incomplete draft' USING ERRCODE='P0422'; END IF;
        p.status := 'published';
    ELSIF op='archiveProduct' THEN
        IF p.status<>'published' THEN RAISE EXCEPTION 'state conflict' USING ERRCODE='P0409'; END IF;
        p.status := 'archived';
    ELSIF op='deleteProduct' THEN p.status := 'deleted'; p.photo := NULL; p.photo_type := NULL;
    END IF;
    UPDATE product SET (title,description,category,attributes,logistics,photo_type,photo,price,stock,status,version)=
        (p.title,p.description,p.category,p.attributes,p.logistics,p.photo_type,p.photo,p.price,p.stock,p.status,p.version)
        WHERE tenant_id=t AND id=p.id;
    RETURN end_request(t,a,op,k,jsonb_build_object('productId',p.id,'version',p.version,'status',p.status));
END $$;

-- S2. Замена состава корзины, включая пустую корзину. Уникальность productId защищает расчёт и резерв.
CREATE FUNCTION put_cart(t uuid,a uuid,k uuid,b jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c cart; cached jsonb; items jsonb := b->'items';
BEGIN
    cached := begin_request(t,a,'putCart',k,b); IF cached IS NOT NULL THEN RETURN cached; END IF;
    IF EXISTS (SELECT 1 FROM jsonb_to_recordset(items) i("productId" uuid,quantity int) LEFT JOIN product p
        ON p.tenant_id=t AND p.id=i."productId" AND p.status='published'
        GROUP BY i."productId" HAVING count(*)>1 OR NOT bool_and(p.id IS NOT NULL AND i.quantity>0))
    THEN RAISE EXCEPTION 'duplicate, invalid or missing item' USING ERRCODE='P0422'; END IF;
    INSERT INTO cart VALUES(t,a,0,'[]',now()) ON CONFLICT DO NOTHING;
    UPDATE cart SET version=version+1,items=b->'items',updated_at=now() WHERE (tenant_id,buyer_id)=(t,a)
        AND version=(b->>'expectedVersion')::bigint RETURNING * INTO c;
    IF NOT FOUND THEN
        SELECT * INTO c FROM cart WHERE tenant_id=t AND buyer_id=a;
        PERFORM version_conflict(c.version,coalesce(c.items,'[]'::jsonb));
    END IF;
    RETURN end_request(t,a,'putCart',k,jsonb_build_object('version',c.version,'items',c.items));
END $$;

-- S4. Совместная блокировка в createOrder сериализует изменение набора активных акций
-- одного tenant, включая добавление ранее не существовавшей акции.
CREATE FUNCTION save_promotion(t uuid,a uuid,k uuid,pid uuid,b jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE cached jsonb; n bigint;
BEGIN
    cached := begin_request(t,a,'savePromotion',k,jsonb_build_array(pid,b)); IF cached IS NOT NULL THEN RETURN cached; END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('promo:'||t::text,0));
    SELECT version INTO n FROM promotion WHERE tenant_id=t AND id=pid;
    IF coalesce(n,0) IS DISTINCT FROM (b->>'expectedVersion')::bigint THEN PERFORM version_conflict(n); END IF;
    INSERT INTO promotion VALUES(t,pid,coalesce(n,0)+1,b->>'name',(b->>'startsAt')::timestamptz,(b->>'endsAt')::timestamptz,
        strings(b->'categories'),strings(b->'customerGroups'),(b->>'minimumCartKopecks')::bigint,(b->>'discountPercent')::int,
        b#>>'{poster,mediaType}',decode(b#>>'{poster,data}','base64'),b->>'landingText',b#>>'{offer,mediaType}',decode(b#>>'{offer,data}','base64'))
    ON CONFLICT(tenant_id,id) DO UPDATE SET (version,name,starts_at,ends_at,categories,customer_groups,minimum_cart,discount,
        poster_type,poster,landing_text,offer_type,offer)=(excluded.version,excluded.name,excluded.starts_at,excluded.ends_at,
        excluded.categories,excluded.customer_groups,excluded.minimum_cart,excluded.discount,excluded.poster_type,excluded.poster,
        excluded.landing_text,excluded.offer_type,excluded.offer) RETURNING version INTO n;
    RETURN end_request(t,a,'savePromotion',k,jsonb_build_object('promotionId',pid,'version',n));
END $$;

-- S2. Предрасчёт читает один MVCC-снимок. Те же правила используются при записи заказа.
CREATE FUNCTION quote_checkout(t uuid,a uuid,b jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE c cart; d jsonb := b->'delivery'; fee bigint; lines jsonb; valid boolean; amount bigint;
    at_time timestamptz := clock_timestamp();
BEGIN
    SELECT * INTO c FROM cart WHERE tenant_id=t AND buyer_id=a;
    IF NOT FOUND OR c.version IS DISTINCT FROM (b->>'cartVersion')::bigint THEN PERFORM version_conflict(c.version,coalesce(c.items,'[]'::jsonb)); END IF;
    SELECT s.fee INTO fee FROM delivery_slot s WHERE (s.tenant_id,s.carrier,s.method,s.starts_at,s.ends_at)=
        (t,d->>'carrier',d->>'method',(d->>'slotStart')::timestamptz,(d->>'slotEnd')::timestamptz) AND s.starts_at>at_time;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown or expired delivery slot' USING ERRCODE='P0409'; END IF;
    WITH selected AS (
        SELECT p.id,p.category,p.price,i.quantity,p.stock-p.reserved>=i.quantity AND
            i.quantity<=(p.logistics->>'maxUnitsPerOrder')::int AND (p.logistics->'deliveryMethods') ? (d->>'method') AS ok,
            sum(p.price::numeric*i.quantity) OVER () AS gross
        FROM jsonb_to_recordset(c.items) i("productId" uuid,quantity int) JOIN product p ON p.tenant_id=t AND p.id=i."productId"
        WHERE p.status='published' AND (b->'productIds') ? p.id::text
    ), priced AS (
        SELECT s.*,x.id AS promotion_id, floor(s.price::numeric*coalesce(x.discount,0)/100)::bigint AS saving
        FROM selected s LEFT JOIN LATERAL (
            SELECT pr.id,pr.discount FROM promotion pr WHERE pr.tenant_id=t AND pr.starts_at<=at_time AND at_time<pr.ends_at
            AND (cardinality(pr.categories)=0 OR s.category=ANY(pr.categories)) AND pr.minimum_cart<=s.gross
            AND (cardinality(pr.customer_groups)=0 OR EXISTS (SELECT 1 FROM buyer_group g WHERE g.tenant_id=t AND g.buyer_id=a AND g.group_name=ANY(pr.customer_groups)))
            ORDER BY pr.discount DESC,pr.id LIMIT 1
        ) x ON true
    ) SELECT jsonb_agg(jsonb_build_object('productId',id,'quantity',quantity,'unitPriceKopecks',price,'discountKopecks',saving,
            'promotionIds',CASE WHEN promotion_id IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(promotion_id) END) ORDER BY id),
            count(*)>0 AND count(*)=jsonb_array_length(b->'productIds') AND bool_and(ok),sum((price-saving)::numeric*quantity)::bigint
      INTO lines,valid,amount FROM priced;
    IF valid IS DISTINCT FROM true THEN RAISE EXCEPTION 'cart selection, stock or delivery changed' USING ERRCODE='P0409'; END IF;
    RETURN jsonb_build_object('cartVersion',c.version,'lines',lines,'itemsKopecks',amount,'deliveryKopecks',fee,'totalKopecks',amount+fee,'delivery',d);
END $$;

-- Две логические очереди charge и book. В сообщении только orderId (остальные колонки — метаданные доставки).
-- Контракты S2: ../api/charge.schema.json и ../api/book.schema.json. orderId из PK заказа,
-- уникальность пары (kind,order_id) делает enqueue идемпотентным. payload строится из order_id при чтении.
CREATE TABLE outbox (
    job_id uuid PRIMARY KEY DEFAULT gen_random_uuid(), kind text NOT NULL CHECK (kind IN ('charge','book')),
    order_id uuid NOT NULL REFERENCES customer_order, state text NOT NULL DEFAULT 'ready' CHECK (state IN ('ready','leased','done','manual')),
    next_at timestamptz NOT NULL DEFAULT now(), lease_until timestamptz, fence bigint NOT NULL DEFAULT 0,
    first_attempt timestamptz, attempts integer NOT NULL DEFAULT 0, last_error text, finished_at timestamptz,
    UNIQUE(kind,order_id)
);
CREATE INDEX outbox_due ON outbox (kind,next_at,job_id) WHERE state IN ('ready','leased');
CREATE FUNCTION create_order(t uuid,a uuid,k uuid,b jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE cached jsonb; calc jsonb; oid uuid; new_cart_version bigint; d jsonb := b->'delivery';
BEGIN
    cached := begin_request(t,a,'createOrder',k,b); IF cached IS NOT NULL THEN RETURN cached; END IF;
    PERFORM 1 FROM buyer_payment_method WHERE tenant_id=t AND buyer_id=a AND method_ref=b->>'paymentMethodRef' FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'payment method missing' USING ERRCODE='P0404'; END IF;
    PERFORM 1 FROM cart WHERE tenant_id=t AND buyer_id=a FOR UPDATE;
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('promo:'||t::text,0));
    PERFORM 1 FROM delivery_slot WHERE (tenant_id,carrier,method,starts_at,ends_at)=(t,d->>'carrier',d->>'method',
        (d->>'slotStart')::timestamptz,(d->>'slotEnd')::timestamptz) FOR SHARE;
    PERFORM 1 FROM product WHERE tenant_id=t AND id IN (SELECT value::uuid FROM jsonb_array_elements_text(b->'productIds')) ORDER BY id FOR UPDATE;
    calc := quote_checkout(t,a,b);
    IF calc IS DISTINCT FROM b->'expected' THEN RAISE EXCEPTION 'quote changed' USING ERRCODE='P0409'; END IF;
    UPDATE product p SET reserved=p.reserved+i.quantity FROM jsonb_to_recordset(calc->'lines') i("productId" uuid,quantity int)
        WHERE p.tenant_id=t AND p.id=i."productId";
    UPDATE cart c SET version=version+1,updated_at=now(),items=coalesce((SELECT jsonb_agg(i.item ORDER BY i.pos)
        FROM jsonb_array_elements(c.items) WITH ORDINALITY AS i(item,pos) WHERE NOT ((b->'productIds') ? (i.item->>'productId'))),'[]')
        WHERE tenant_id=t AND buyer_id=a RETURNING version INTO STRICT new_cart_version;
    INSERT INTO customer_order(tenant_id,buyer_id,quote,payment_method_ref) VALUES(t,a,calc,b->>'paymentMethodRef') RETURNING id INTO oid;
    INSERT INTO outbox(kind,order_id) VALUES('charge',oid);
    RETURN end_request(t,a,'createOrder',k,jsonb_build_object('orderId',oid,'status','pending','cartVersion',new_cart_version));
END $$;
CREATE FUNCTION get_order(t uuid,a uuid,oid uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_strip_nulls(jsonb_build_object('orderId',id,'status',status,'quote',quote,'deliveryBookingId',booking_id,'receipt',
        CASE WHEN payment_id IS NOT NULL THEN jsonb_build_object('paymentId',payment_id,'receiptRef',receipt_ref,'amountKopecks',paid_amount) END))
    FROM customer_order WHERE tenant_id=t AND buyer_id=a AND id=oid
$$;

-- S3. OFFSET извлекается адаптером из непрозрачного cursor, привязанного к фильтрам и порядку.
-- Запрашиваем limit+1 строку, чтобы определить наличие следующей страницы. API кодирует nextOffset в nextCursor.
CREATE FUNCTION search_products(t uuid,b jsonb,offst int) RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH page AS (
        SELECT id,seller_id,title,price,stock>reserved AS available,
            CASE WHEN b->>'sort'='price_asc' THEN price END AS asc_price,
            CASE WHEN b->>'sort'='price_desc' THEN price END AS desc_price,
            CASE WHEN coalesce(b->>'sort','newest')='newest' THEN created_at END AS newest
        FROM product WHERE tenant_id=t AND status='published'
        AND (coalesce(b->>'q','')='' OR to_tsvector('simple',title || ' ' || coalesce(description,'')) @@ plainto_tsquery('simple',b->>'q'))
        AND (b->>'category' IS NULL OR category=b->>'category') AND (b->>'minPriceKopecks' IS NULL OR price>=(b->>'minPriceKopecks')::bigint)
        AND (b->>'maxPriceKopecks' IS NULL OR price<=(b->>'maxPriceKopecks')::bigint)
        AND (b->>'inStock' IS NULL OR (stock>reserved)=(b->>'inStock')::boolean)
        ORDER BY asc_price,desc_price DESC,newest DESC,id LIMIT (coalesce((b->>'limit')::int,20)+1) OFFSET offst
    ), ranked AS (SELECT *,row_number() OVER (ORDER BY asc_price,desc_price DESC,newest DESC,id) AS pos FROM page)
    SELECT jsonb_strip_nulls(jsonb_build_object('items',coalesce(jsonb_agg(jsonb_build_object('productId',id,'sellerId',seller_id,
        'title',title,'priceKopecks',price,'available',available) ORDER BY pos) FILTER (WHERE pos<=coalesce((b->>'limit')::int,20)),'[]'),
        'nextOffset',CASE WHEN count(*)>coalesce((b->>'limit')::int,20) THEN offst+coalesce((b->>'limit')::int,20) END,
        -- Главная страница включает один публичный анонс. Право на скидку считается в checkout.
        'homePromotion',CASE WHEN offst=0 AND b->>'cursor' IS NULL AND coalesce(b->>'sort','newest')='newest'
          AND coalesce(b->>'q','')='' AND b->>'category' IS NULL AND b->>'minPriceKopecks' IS NULL
          AND b->>'maxPriceKopecks' IS NULL AND b->>'inStock' IS NULL THEN (
            SELECT jsonb_build_object('promotionId',pr.id,'name',pr.name,'landingText',pr.landing_text,
                'poster',jsonb_build_object('mediaType',pr.poster_type,'data',replace(encode(pr.poster,'base64'),E'\n','')),
                'offer',jsonb_build_object('mediaType',pr.offer_type,'data',replace(encode(pr.offer,'base64'),E'\n','')))
            FROM promotion pr WHERE pr.tenant_id=t AND pr.starts_at<=statement_timestamp() AND pr.ends_at>statement_timestamp()
            ORDER BY pr.starts_at DESC,pr.id LIMIT 1) END)) FROM ranked
$$;
CREATE FUNCTION get_product(t uuid,pid uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('productId',p.id,'sellerId',p.seller_id,'sellerName',m.display_name,
        'title',p.title,'description',p.description,'category',p.category,'attributes',p.attributes,'priceKopecks',p.price,
        'available',p.stock>p.reserved,'logistics',p.logistics,'photo',jsonb_build_object('mediaType',p.photo_type,'data',replace(encode(p.photo,'base64'),E'\n','')))
    FROM product p JOIN merchant_profile m USING(tenant_id,seller_id) WHERE p.tenant_id=t AND p.id=pid AND p.status='published'
$$;

-- S2, после ответа. Для каждой очереди вся группа запрашивает до 8 работ суммарно
-- каждые 50 мс. Лизинг 30 с покрывает вызов провайдера и фиксацию ответа. Результат с
-- просроченным/чужим fence не меняет заказ. Любой повтор провайдеру использует тот же orderId.
CREATE FUNCTION claim_jobs(queue text) RETURNS TABLE(job_id uuid,fence bigint,lease_until timestamptz,event jsonb,provider_input jsonb)
LANGUAGE plpgsql AS $$
DECLARE j outbox; o customer_order; ts timestamptz := clock_timestamp();
BEGIN
    FOR j IN SELECT x.* FROM outbox x WHERE x.kind=queue AND x.state IN ('ready','leased') AND x.next_at<=ts
        ORDER BY x.next_at,x.job_id LIMIT 8 FOR UPDATE SKIP LOCKED LOOP
        SELECT * INTO STRICT o FROM customer_order WHERE id=j.order_id;
        IF j.first_attempt + interval '24 hours' <= ts THEN
            UPDATE outbox x SET state='manual',lease_until=NULL,finished_at=ts,last_error='retry window expired' WHERE x.job_id=j.job_id;
            UPDATE customer_order SET status='manual_review' WHERE id=j.order_id;
            CONTINUE;
        END IF;
        UPDATE outbox x SET state='leased',fence=x.fence+1,first_attempt=coalesce(x.first_attempt,ts),attempts=x.attempts+1,
            lease_until=least(ts+interval '30 seconds',coalesce(x.first_attempt,ts)+interval '24 hours'),
            next_at=least(ts+interval '30 seconds',coalesce(x.first_attempt,ts)+interval '24 hours')
            WHERE x.job_id=j.job_id RETURNING x.job_id,x.fence,x.lease_until INTO job_id,fence,lease_until;
        event := jsonb_build_object('orderId',j.order_id);
        IF queue='charge' THEN provider_input := event||jsonb_build_object('amountKopecks',o.quote->'totalKopecks','paymentMethodRef',o.payment_method_ref);
        ELSE provider_input := event||jsonb_build_object('delivery',o.quote->'delivery','items',
            (SELECT jsonb_agg(jsonb_build_object('productId',l->'productId','quantity',l->'quantity')) FROM jsonb_array_elements(o.quote->'lines') l));
        END IF;
        RETURN NEXT;
    END LOOP;
END $$;

-- record получает outcome: success / declined (окончательный отказ в списании) /
-- permanent (окончательный отказ брони или нужна ручная сверка) / retry (в т.ч. неопределённый ответ).
-- Успех содержит orderId и поля OpenAPI провайдера. При отказе detail.code — код причины;
-- для HTTP 429 воркер передаёт code=rate_limited и целое retryAfterSeconds из Retry-After (секунды ≥1).
-- Если заголовок 429 нарушает контракт, воркер передаёт permanent и отправляет заказ на сверку.
CREATE FUNCTION record_job(queue text,jid uuid,token bigint,outcome text,detail jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j outbox; o customer_order; ts timestamptz; retry_seconds numeric; delay_seconds integer;
BEGIN
    SELECT * INTO j FROM outbox WHERE kind=queue AND job_id=jid FOR UPDATE;
    ts := clock_timestamp();
    IF NOT FOUND OR j.fence<>token OR j.state<>'leased' OR j.lease_until<=ts THEN RETURN 'stale_or_finished'; END IF;
    SELECT * INTO STRICT o FROM customer_order WHERE id=j.order_id FOR UPDATE;
    IF outcome='retry' AND ts<j.first_attempt+interval '24 hours' THEN
        delay_seconds := least(300, 2^least(j.attempts,9))::int;
        IF detail->>'code'='rate_limited' OR detail ? 'retryAfterSeconds' THEN
            IF jsonb_typeof(detail->'retryAfterSeconds') IS DISTINCT FROM 'number' THEN
                RAISE EXCEPTION 'missing numeric Retry-After' USING ERRCODE='P0422';
            END IF;
            retry_seconds := (detail->>'retryAfterSeconds')::numeric;
            IF retry_seconds<1 OR trunc(retry_seconds)<>retry_seconds THEN
                RAISE EXCEPTION 'invalid Retry-After' USING ERRCODE='P0422';
            END IF;
            -- После 24 ч claim_jobs отправит запись на сверку, не вызывая провайдера.
            delay_seconds := greatest(delay_seconds,least(retry_seconds,86400)::int);
        END IF;
        UPDATE outbox SET state='ready',lease_until=NULL,last_error=left(detail->>'code',80),
            next_at=least(ts+make_interval(secs=>delay_seconds),j.first_attempt+interval '24 hours') WHERE job_id=jid;
        RETURN 'rescheduled';
    END IF;
    IF outcome='success' AND detail->>'orderId' IS DISTINCT FROM o.id::text THEN RAISE EXCEPTION 'provider order mismatch' USING ERRCODE='P0422'; END IF;
    IF queue='charge' AND outcome IN ('success','declined') THEN
        IF outcome='success' AND ((detail->>'amountKopecks')::bigint IS DISTINCT FROM (o.quote->>'totalKopecks')::bigint
            OR nullif(detail->>'paymentId','') IS NULL OR nullif(detail->>'receiptRef','') IS NULL)
        THEN RAISE EXCEPTION 'payment result mismatch' USING ERRCODE='P0422'; END IF;
        -- При decline разблокируем единицы, при success вычитаем их и из резерва, и из физического остатка.
        -- Удаление карточки оставляет строку-надгробие до разрешения открытых резервов.
        PERFORM 1 FROM product WHERE tenant_id=o.tenant_id AND id IN (SELECT (l->>'productId')::uuid FROM jsonb_array_elements(o.quote->'lines') l) ORDER BY id FOR UPDATE;
        UPDATE product p SET reserved=p.reserved-i.quantity,version=p.version+CASE WHEN outcome='success' THEN 1 ELSE 0 END,stock=p.stock-CASE WHEN outcome='success' THEN i.quantity ELSE 0 END
            FROM jsonb_to_recordset(o.quote->'lines') i("productId" uuid,quantity int) WHERE p.tenant_id=o.tenant_id AND p.id=i."productId";
        IF outcome='success' THEN
            UPDATE customer_order SET status='paid',payment_id=detail->>'paymentId',receipt_ref=detail->>'receiptRef',paid_amount=(detail->>'amountKopecks')::bigint WHERE id=o.id;
            INSERT INTO outbox(kind,order_id) VALUES('book',o.id);
        ELSE UPDATE customer_order SET status='payment_failed' WHERE id=o.id;
        END IF;
    ELSIF queue='book' AND outcome='success' THEN
        IF nullif(detail->>'bookingId','') IS NULL THEN RAISE EXCEPTION 'missing bookingId' USING ERRCODE='P0422'; END IF;
        UPDATE customer_order SET status='confirmed',booking_id=detail->>'bookingId' WHERE id=o.id;
    ELSIF outcome IN ('permanent','retry') THEN
        UPDATE customer_order SET status='manual_review' WHERE id=o.id;
        UPDATE outbox SET state='manual',lease_until=NULL,finished_at=ts,last_error=left(detail->>'code',80) WHERE job_id=jid;
        RETURN 'manual';
    ELSE RAISE EXCEPTION 'unsupported outcome' USING ERRCODE='P0422';
    END IF;
    UPDATE outbox SET state='done',lease_until=NULL,finished_at=ts,last_error=left(detail->>'code',80) WHERE job_id=jid;
    RETURN 'recorded';
END $$;

-- Привязка параметров: tenant, actor, key передаются отдельно от тела; pid — параметр пути.
-- NULL при одиночном чтении q_get_{order,product} адаптер переводит в HTTP 404.
PREPARE q_create_draft(uuid,uuid,uuid,jsonb) AS SELECT change_product($1,$2,$3,'createDraft',NULL,$4);       -- 3a S1
PREPARE q_publish_product(uuid,uuid,uuid,uuid,jsonb) AS SELECT change_product($1,$2,$3,'publishProduct',$4,$5); -- 3b S1
PREPARE q_put_cart(uuid,uuid,uuid,jsonb) AS SELECT put_cart($1,$2,$3,$4);                                     -- 3c S2
PREPARE q_quote_checkout(uuid,uuid,jsonb) AS SELECT quote_checkout($1,$2,$3);                                 -- 3d S2
PREPARE q_create_order(uuid,uuid,uuid,jsonb) AS SELECT create_order($1,$2,$3,$4);                             -- 3e S2
PREPARE q_get_order(uuid,uuid,uuid) AS SELECT get_order($1,$2,$3);                                            -- 3f S2
PREPARE q_search_products(uuid,jsonb,integer) AS SELECT search_products($1,$2,$3);                             -- 3g S3
PREPARE q_get_product(uuid,uuid) AS SELECT get_product($1,$2);                                                 -- 3h S3
PREPARE q_save_promotion(uuid,uuid,uuid,uuid,jsonb) AS SELECT save_promotion($1,$2,$3,$4,$5);                  -- 3i S4
PREPARE q_update_product(uuid,uuid,uuid,uuid,jsonb) AS SELECT change_product($1,$2,$3,'updateProduct',$4,$5);  -- 3j S5
PREPARE q_archive_product(uuid,uuid,uuid,uuid,jsonb) AS SELECT change_product($1,$2,$3,'archiveProduct',$4,$5);-- 3k S5
PREPARE q_delete_product(uuid,uuid,uuid,uuid,jsonb) AS SELECT change_product($1,$2,$3,'deleteProduct',$4,$5);  -- 3l S5
PREPARE q_claim_payments AS SELECT * FROM claim_jobs('charge');                                               -- 5a S2
PREPARE q_record_payment(uuid,bigint,text,jsonb) AS SELECT record_job('charge',$1,$2,$3,$4);                   -- 5b S2
PREPARE q_claim_deliveries AS SELECT * FROM claim_jobs('book');                                               -- 5c S2
PREPARE q_record_delivery(uuid,bigint,text,jsonb) AS SELECT record_job('book',$1,$2,$3,$4);                    -- 5d S2
