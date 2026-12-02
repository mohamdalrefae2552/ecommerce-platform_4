# المتطلب السادس — المراقبة وتتبع الأعطال

تشغّل المراقبة من جذر المشروع باستخدام Git Bash. التهيئة تستخدم حسابات المشروع وقاعدة البيانات الحالية.

## 1. ابدأ المراقبة

```bash
make monitor-up
```

- [لوحة Grafana](http://localhost:3000/d/ecommerce-r6) تعرض معدل الطلبات لكل نسخة بعنوان حاويتها، وزمن الاستجابة p50 وp95 وp99، ومعدل 4xx و5xx، وحجم طوابير RabbitMQ.
- [حالة Prometheus](http://localhost:9090/targets) تعرض نجاح جمع القياسات من المجمّع ومن RabbitMQ. [التنبيهات](http://localhost:9090/alerts) تعرض حالتي Pending وFiring. رابطا العرض محليان على loopback.
- بعد تفعيل المراقبة، استخدم `MONITOR=1` عند تشغيل أوامر تعيد إنشاء الحاويات، مثل `make MONITOR=1 up` و`make MONITOR=1 scale`. هذا يبقي إعداد المراقبة ضمن Compose.

## 2. نفّذ الإثبات

فعّل البريد المحلي في العمّال الثلاثة قبل التجربة، لأن الطلب يخص حسابًا تجريبيًا:

```bash
MAIL_HOST=mailpit MAIL_PORT=1025 MAIL_USERNAME= MAIL_PASSWORD= \
MAIL_FROM_ADDRESS=no-reply@ecommerce.local \
docker compose -f compose.yaml -f compose.dev.yaml -f compose.monitoring.yaml \
  up -d --no-deps --force-recreate --wait --scale worker-mail=3 worker-mail

make demo-r6
```

1. اترك Grafana مفتوحة أثناء تشغيل **500 طلب**. أشر إلى منحنيات النسخ وزمن الاستجابة.
2. السكربت ينشئ طلبًا واحدًا ويطبع سجلات JSON تحمل نفس `request_id` عند Laravel، وطلب `ReserveStock` في المستودع، ثم نشر الرسالة في الـOutbox وعامل البريد. معرّف الطلب ومعرّف رسالة AMQP يساعدان في مطابقة الأحداث.
3. السكربت يوقف `inventory` مؤقتًا وينتظر التنبيه `InventoryUnavailable` إلى أن يصل `firing`. يعيد تشغيل المستودع ويتأكد أن مقياس الصحة رجع إلى 1. نفّذ التجربة على جهاز العرض المحلي. إذا انقطع التيرمنال بالقوة، استعد الحاوية بأمر `docker compose -f compose.yaml -f compose.dev.yaml -f compose.monitoring.yaml start inventory`.

## 3. وين التنفيذ؟

| الجزء | الملف |
|---|---|
| التقاط الاستجابات والوقت وعنوان النسخة | `infra/nginx/nginx.conf` ثم `infra/monitoring/nginx-access.conf` |
| العدادات وHistogram وفحص صحة المستودع | `infra/monitoring/exporter.py` |
| جمع المقاييس وقواعد التنبيه | `infra/monitoring/prometheus.yml` و`infra/monitoring/alerts.yml` |
| إنشاء لوحة Grafana عند التشغيل | `infra/monitoring/grafana/dashboards/ecommerce.json` |
| تمرير المعرّف عبر HTTP وgRPC | `RequestId.php` و`GrpcInventoryGateway.php` و`RequestIdServerInterceptor.java` |
| حفظ المعرّف وإرساله مع الحدث | `Outbox.php` و`OutboxMessage.php` و`AmqpPublisher.php` و`AmqpConsumer.php` |
| حماية سجلات PHP | `SafeJsonFormatter.php` يكتب حقول تشغيل محددة ويستبعد نصوص الاستثناءات والبيانات الخام |

حد تراكم الطابور التشغيلي **20 رسالة جاهزة لمدة 15 ثانية**. تنبيه الأخطاء يطلق عند تجاوز **5% من ردود 5xx** ضمن آخر دقيقة مع عشر استجابات على الأقل واستمرار الشرط 15 ثانية. مقاييس Nginx تقيس الوقت من منظور العميل وتُحسب بحسب آخر upstream في حال إعادة المحاولة. الإرسال الداخلي للمجمّع عبر syslog/UDP قد يفقد عينات أثناء تعطل المجمّع. سجلات stdout تبقى مصدر التدقيق.
