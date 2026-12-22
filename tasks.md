***

use breadcrumbs/list view navigation same as vermehrung? Not sure it is better.

---

A few days after 3.2.29 is live, end the transitional phase on both servers:

for h in 172.105.79.66 139.162.190.8; do ssh root@$h 'docker exec -i ae_db psql -U postgres -d ae -v ON_ERROR_STOP=1 < /root/ae/migrations/2026-12-22-security.user-columns.sql && docker exec -i ae_db psql -U postgres -d ae -v ON_ERROR_STOP=1 < /root/ae/tests/security_check.sql | tail -n 2'; done

---
