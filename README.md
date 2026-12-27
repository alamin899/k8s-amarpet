# k8s-amarpet

Kubernetes manifests for AmarPet (Laravel backend + Next.js customer site),
modelled on the RoboDoc manifests (`k8s-robodoc`, branch
`k8s-segregate-nginx-scheduler`).

Status on 2026-12-27: deployed to the DOKS cluster (the RoboDoc one), in
namespace `amarpet`, from images built on branch `k8s` (backend `bf495120`,
customer `31db334a`). The pods answer through the gateway, but no public
traffic reaches them yet: DNS and the edge still point at the old server
`152.42.206.135`, which keeps serving production. The scheduler is at 0
replicas until the switch (see "Switching traffic").

## What it runs (namespace `amarpet`)

| Workload | Containers | Replicas | Autoscaling |
|---|---|---|---|
| `amarpet-backend-production` | php-fpm (port 9000) + nginx (port 80) | 1–3 | CPU 70% of the php-fpm container |
| `amarpet-backend-queue-production` | `php artisan queue:work` | 2–4 | CPU 70% |
| `amarpet-backend-scheduler-production` | `php artisan schedule:work` | 0 now, 1 after the switch | none (more than one would run every scheduled task twice) |
| `amarpet-customer-production` | Next.js standalone (`node server.js`, port 3000) | 1–3 | CPU above 500m per pod |

Traffic: edge nginx / Cloudflare → Envoy Gateway `amarpet-prod` (NodePort) →
`admin.amarpet.com` to the backend Service :80, `amarpet.com` and
`www.amarpet.com` to the customer Service :3000.

Redis (cache, sessions, queue) is the one RoboDoc already runs in the same
cluster: `redis.redis.svc.cluster.local:6379`, from `k8s-robodoc/redis`.
AmarPet has no Redis of its own, so these manifests only work in that cluster.

## Folders

| Folder | What it is |
|---|---|
| `namespace.yaml` | Namespace `amarpet` |
| `amarpet-backend-k8s-production/` | Backend web, queue, scheduler, nginx config, autoscalers, ConfigMap, Secret |
| `amarpet-frontend-k8s-production/` | Customer site deployment, autoscaler, ConfigMap, Secret |
| `envoy-gateway/` | EnvoyProxy, GatewayClass, Gateway and the two HTTP routes |
| `edge-nginx/` | Copies of the two nginx site files installed on the edge server `174.138.30.43` (`/etc/nginx/sites-available/amarpet-admin`, `amarpet-customer`) |

## Images

| Part | Repository | Branch | Build | Image tag |
|---|---|---|---|---|
| Backend | `APN081-Amarpet-Admin-Panel` | `k8s` | `docker build --target production .` | `apn081-amarpet-backend-prod:k8s-fpm` |
| Customer | `APN081-Amarpet-Customer-Panel` | `k8s` | `docker build --target k8s .` | `apn081-amarpet-customer-prod:k8s-standalone` |

Registry: `registry.digitalocean.com/appnapglobal`. Build for `linux/amd64`.

In both repos the default Dockerfile target is still the image the existing
tag-based deploy builds, so that deploy is unchanged.

- **Backend.** New `production` target and `docker/k8s/` (entrypoint,
  php.ini, php-fpm pool). php-fpm only, no `.env` inside, role chosen by
  `args`: `fpm` (default), `queue`, `scheduler`.
- **Customer.** New `k8s` target: no `.env` inside, runs as user `node`.
  The build needs `.env` with only the `NEXT_PUBLIC_*` values from
  `configmap.yaml` plus `NEXT_PUBLIC_JWT_SECRET_TOKEN` from `secret.yaml`
  (Next.js compiles them into the JavaScript). The build calls the
  production API to pre-render pages.

## What was changed to use less CPU and memory

Backend (`APN081-Amarpet-Admin-Panel`):

| Change | Effect |
|---|---|
| Config, route and event caches built when the container starts | The old container clears them at start and rebuilds the configuration on every request |
| Blade icon manifest built at start (`icons:cache`) | Admin pages no longer scan the icon folders |
| Authoritative class map (`composer dump-autoload --classmap-authoritative`) | Classes are found from one array, no disk search |
| `opcache.validate_timestamps=0`, larger realpath cache | No file checks per request |
| Six unused PHP extensions left out (`ds`, `mcrypt`, `mysqli`, `pcov`, `redis`, `uploadprogress`), plus msmtp, perl, wget | Less memory per process; image 717MB instead of 1.11GB |
| No CLI opcache for the queue and scheduler | Less memory in those two pods |
| nginx, queue and scheduler out of the web container, no supervisor | Each part is sized and scaled on its own |
| `SENTRY_TRACES_SAMPLE_RATE` 1.0 → 0.1 (ConfigMap) | One request in ten is traced instead of all |

Customer (`APN081-Amarpet-Customer-Panel`):

| Change | Effect |
|---|---|
| Node.js heap capped at 384MB (`NODE_OPTIONS` in the `k8s` target) | Memory is collected instead of growing; the old container is at 1.1GB |
| `images.minimumCacheTTL` 60s → 1 day (`next.config.js`) | A product picture is resized once a day, not once a minute. Browsers also keep it for a day |
| Sitemap data kept in memory for 10 minutes (`api/sitemap/index.js`) | The four sitemap pages make one backend call, not one each per request |
| Sentry server tracing 100% → 10% (`sentry.server.config.js`, `sentry.edge.config.js`) | Less work per page render. Set `SENTRY_TRACES_SAMPLE_RATE` to change it |
| `NEXTAUTH_URL_INTERNAL=http://127.0.0.1:3000` (ConfigMap) | Session checks stay inside the pod |
| Dependencies installed in their own image layer | Faster rebuilds only; no runtime effect |

Measured locally (arm64 laptop, same env for both, empty test database), so
the ratios matter more than the absolute numbers:

| | Old-style image | New |
|---|---|---|
| Backend CPU per request | ~34 ms | ~12–14 ms |
| Backend memory, idle after load | 275Mi (one container) | ~130Mi (web 53 + nginx 7 + queue 24 + scheduler 43) |
| Customer memory after 355 page and image requests | 182–230Mi, heap limit 2096MB | 160–215Mi, heap limit 432MB |

The customer memory gain does not show in a short test; it comes from the
heap limit, which stops the slow growth seen on the old server.

## What was tested

All on a laptop, with the values from the ConfigMaps and Secrets, against a
throwaway MySQL and Redis (the backend) and the production API (the customer
site, read-only requests).

Backend:

- The six extensions left out: none of their 168 functions and classes is
  used in `app/`, `config/`, `routes/`, `database/` or `resources/`; the only
  mentions are optional drivers inside vendor packages.
- `php artisan route:list` gives the same output size as on the old server
  (142894 bytes, 277 routes).
- All 146 GET routes without parameters requested through nginx + php-fpm:
  no errors except three that fail the same way on the old server
  (`/api-docs`, `/api-docs.openapi`, `/download-csv`).
- PDF (mpdf, dompdf), Excel export, image conversion (webp, jpeg, png),
  Bangla number formatting, Redis, cache, database, and `env()` under a
  cached configuration all work. GD supports the same formats as on the old
  server.
- Queue role processed a dispatched job; scheduler role starts and stays up.

Customer:

- 29 paths (home, category, brand, blog, product, search, sign-in, cart,
  checkout, sitemaps, catalog feed, auth API, image optimizer, 404) return
  the same status as `https://amarpet.com`, and the four sitemaps and the
  catalog feed are byte-for-byte the same size.
- `/api/revalidate` rewrites pages as the non-root user; a wrong token gets 401.
- 355 mixed page and image requests, twice: all 200, no restart.

Not tested: signing in as an admin or a customer, placing an order, payment,
SMS, file upload to Spaces, Elasticsearch search, and anything under real
traffic. Those need the real database and services.

## ConfigMap and Secret

Both come from the production containers on `152.42.206.135` (the `.env`
inside each image), read on 2026-12-27.

- `configmap.yaml` and `secret.yaml` hold the real values and are gitignored. The `*.example.yaml` files have the same keys
  with empty values.
- Backend: 87 keys in the ConfigMap, 30 in the Secret (every key whose name
  has PASSWORD, SECRET, KEY, TOKEN, DSN, WEBHOOK, CONNECTION_STRING or BYPASS).
- Customer: 16 keys in the ConfigMap (14 from the server, 2 new), 3 in the Secret (`NEXTAUTH_SECRET`,
  `NEXT_PUBLIC_JWT_SECRET_TOKEN`, `BACKEND_SECRET_TOKEN`).

Changed from the server values:

| Key | Server | Here | Why |
|---|---|---|---|
| `REDIS_HOST` | `redis-prod` | `redis.redis.svc.cluster.local` | The RoboDoc cluster Redis; `redis-prod` is a container on the old server |
| `REDIS_PASSWORD` | old server's password | RoboDoc Redis password | Copied from `k8s-robodoc/redis/01-secret.yaml`; change both together |
| `LOG_CHANNEL` | `stack` | `stderr` | Pods keep no log files; read logs with `kubectl logs` |
| `SENTRY_TRACES_SAMPLE_RATE` (backend) | `1.0` | `0.1` | Trace one request in ten; errors are always reported |
| `NEXTAUTH_URL_INTERNAL` (customer) | not set | `http://127.0.0.1:3000` | Session checks stay inside the pod |
| `SENTRY_TRACES_SAMPLE_RATE` (customer) | not set (code traced 100%) | `0.1` | Same as the backend |

Left out on purpose. These are in the backend image's `.env` on the server but
the app never reads them; they are deploy credentials that the CI step
"Generate .env" copies in:

`KEY`, `STAGING_KEY`, `SSH_KEY`, `github_token`, `DOCKER_PASSWORD_DEVELOPMENT`,
`DOCKER_USERNAME_DEVELOPMENT`, `DOCKER_CONTAINER_REGISTRY_DEVELOPMENT`,
`SLACK_WEBHOOK`, `HOST`, `PORT`, `USERNAME`, `SSH_PORT`, `STAGING_HOST`,
`STAGING_PORT`, `STAGING_USERNAME`.

## Deploying

Image first, manifests second. Check the context before anything else:

```bash
kubectl config current-context
```

1. Build and push both images (table above).
2. Namespace (Redis is already running in the `redis` namespace):
   ```bash
   kubectl apply -f namespace.yaml
   ```
3. Backend (`regcred.sh` is already filled in with the same registry login
   as RoboDoc, for the `amarpet` namespace; it is gitignored):
   ```bash
   ./amarpet-backend-k8s-production/deploy.sh
   ```
4. Customer:
   ```bash
   ./amarpet-frontend-k8s-production/deploy.sh
   ```
5. Gateway and routes (needs the Envoy Gateway controller in the cluster):
   ```bash
   kubectl apply -k envoy-gateway
   ```
6. Point the edge nginx / DNS at the gateway's NodePort.

Roll back a deployment:

```bash
kubectl -n amarpet rollout undo deployment/amarpet-backend-production
```

## Switching traffic

Checked on the cluster on 2026-12-27: the pods reach the database, Redis and
Elasticsearch, and ten API paths plus the customer pages return the same
content through the gateway as the live site.

1. Test sign-in, an order and a payment against the cluster first (for
   example with a hosts-file entry pointing at the edge once step 2 is in
   place on a test name).
2. The edge server `174.138.30.43` (the one in front of RoboDoc) already
   has both AmarPet sites, copied from the amarpet server's nginx and
   proxying to the gateway NodePort `10.104.0.7:30653`. They listen on
   port 80 only, because the certificates are still on the amarpet server.
   Before or at the DNS switch they need HTTPS: either
   `certbot --nginx --redirect -d admin.amarpet.com` and
   `certbot --nginx --redirect -d amarpet.com -d www.amarpet.com` once
   Cloudflare sends the names to this server, or the existing certificates
   copied over first. Which one depends on the Cloudflare SSL mode: with
   "Full" the origin must answer on 443 from the first request.
   Maintenance page: `touch /var/www/amarpet-maintenance.on` on the edge.
3. At the same moment, stop the old backend container and start the
   scheduler here:
   ```bash
   kubectl -n amarpet scale deployment/amarpet-backend-scheduler-production --replicas=1
   ```
   Also set `replicas: 1` in `deployment-scheduler.yaml`, or the next
   `deploy.sh` puts it back to 0.

## Before going live

- **Network.** `DB_HOST` is the private address of the managed MySQL and
  `ELASTICSEARCH_HOST` is a private IP (`10.104.0.12`). The cluster must be in
  the same DigitalOcean VPC (sgp1), and the database's trusted sources must
  include the cluster.
- **Nothing is copied into Redis.** Sessions, cache and queued jobs in
  `redis-prod` on the old server are not moved: admins sign in again, and jobs still queued
  on the old server at the switch are not processed by the cluster.
- **Run one scheduler only.** While the old container is up, its scheduler
  also runs. Stop it at the switch, or the daily promotion SMS
  (`delivered-order-promotion-sms:trigger`, 14:00) is sent twice.
- **Upload size.** The nginx in the backend pod allows 50M, as the old
  container does. The server's own nginx in front allows 2M for
  `admin.amarpet.com`; keep whatever the edge proxy should enforce.

## Things to know

- **Redis is shared with RoboDoc.** Keys do not collide: AmarPet's start
  with `amarpet_database_` and RoboDoc's with `robodoc_limited_database_`
  (from `APP_NAME`). Memory is shared, though: that Redis is capped at 384mb
  (`maxmemory` in `k8s-robodoc/redis/02-configmap.yaml`) and drops cache and
  session keys of both apps when full. Raise the cap there if it fills up.
  Never run `FLUSHALL`/`FLUSHDB` on it: that clears RoboDoc too.
- **Admin file uploads with more than one backend pod.** Livewire keeps a
  file being uploaded on the pod's local disk (`storage/app/public/livewire-tmp`).
  With 2–3 web pods the upload and the form save can land on different pods
  and the save fails. Until the temporary upload disk is moved to Spaces,
  set `maxReplicas: 1` in `amarpet-backend-k8s-production/hpa.yaml` if this
  shows up.
- **Page refresh with more than one customer pod.** The backend calls
  `/api/revalidate` on the customer site after a product or price change.
  That call reaches one pod; the other pods keep the old page until its
  timer runs out (`ISR_REVALIDATE_SECONDS`, 3600 by default). Set
  `maxReplicas: 1` in `amarpet-frontend-k8s-production/hpa.yaml`, or add a
  lower `ISR_REVALIDATE_SECONDS` to the customer ConfigMap, if that matters.
- **Log viewer.** With `LOG_CHANNEL=stderr` there is no `laravel.log` in the
  pod.
- **Resource numbers come from the local measurements above.** Re-measure
  with `kubectl -n amarpet top pod` under real traffic.
- **Old problems found on the way, not changed here:**
  - The sitemaps on the live site list product addresses under
    `https://admin.amarpet.com/...` (from `NEXT_PUBLIC_SITE_ABSOLUTE_URL`).
  - `php artisan migrate` fails on an empty database at
    `2024_11_17_135423_change_date_to_timestamp_in_product_variations_table`.
    The production database already has it.
  - Every API request writes a row to the site-visit table before it is
    answered (`SiteVisitInformationStore`). That is the largest remaining
    per-request cost; moving it to the queue would change when rows appear.
  - `php artisan view:cache` fails (a package points at a view folder that
    does not exist), so views are compiled on first use, as on the old server.
- **A ConfigMap or Secret change needs a restart** of the pods that use it;
  the `deploy.sh` scripts do that.
