#!/usr/bin/env bash
# Build the demo repository: a tiny Python order service with three layers
# (api -> service -> db) and one planted violation: shop/db reaches up into
# shop/api. Four commits, so churn has some history.
#
#   demo/make-fixture.sh DIR     (DIR must not exist)
set -euo pipefail
d="${1:?usage: make-fixture.sh DIR}"
[ ! -e "$d" ] || { echo "make-fixture: $d already exists" >&2; exit 2; }
mkdir -p "$d/shop/api" "$d/shop/service" "$d/shop/db" "$d/shop/util" "$d/tests"
cd "$d"
git init -q
git config user.email demo@example.com
git config user.name demo
git config commit.gpgsign false
printf '# shop\nA tiny order service. Layers: api -> service -> db. util is shared.\n' > README.md
touch shop/__init__.py shop/api/__init__.py shop/service/__init__.py shop/db/__init__.py shop/util/__init__.py
printf 'def cents(amount):\n    return int(round(amount * 100))\n' > shop/util/money.py
cat > shop/db/orders.py <<'PY'
from shop.util.money import cents

_ORDERS = {}


def save(order_id, total):
    _ORDERS[order_id] = cents(total)
    return order_id


def load(order_id):
    return _ORDERS.get(order_id)
PY
cat > shop/service/orders.py <<'PY'
from shop.db import orders as repo


def place(order_id, total):
    if total <= 0:
        raise ValueError("total must be positive")
    return repo.save(order_id, total)


def get(order_id):
    return repo.load(order_id)
PY
cat > shop/api/handlers.py <<'PY'
from shop.service import orders


def post_order(request):
    return {"id": orders.place(request["id"], request["total"])}


def get_order(request):
    return {"total_cents": orders.get(request["id"])}
PY
printf 'from shop.service import orders\n\n\ndef test_place():\n    assert orders.place("a", 1.5) == "a"\n' > tests/test_orders.py
git add -A && git commit -qm "initial layers"
cat >> shop/db/orders.py <<'PY'


def audit(order_id):
    # Reaches up into the api layer to format the response.
    from shop.api.handlers import get_order
    return get_order({"id": order_id})
PY
git commit -qam "db: add audit"
sed -i.bak 's/raise ValueError("total must be positive")/raise ValueError("order total must be positive")/' shop/service/orders.py && rm shop/service/orders.py.bak
git commit -qam "service: clearer error"
echo "" >> shop/service/orders.py
git commit -qam "service: whitespace"
