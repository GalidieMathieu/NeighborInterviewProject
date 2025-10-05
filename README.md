# Storage Search API

API that finds the **cheapest combination of listings per location** that can store all requested vehicles.

- Vehicles are **10 ft wide** (fixed).
- Each listing is a rectangle (`length` × `width`) with a price in cents.
- Cars are packed inside a listing using **one orientation** (either lengthwise or widthwise), but different listings may choose differently.
- Across the non-longitudinal side we get **lanes = other_side / 10**. Inside each lane, cars line up **along lane length** (true lengthwise packing).
- The solver picks the cheapest set of listings per location using a **need‑state dynamic program (DP)**. No exponential subset enumeration.

---

## Endpoints

- `GET /` — health/info + example payload.
- `POST /` — main API.

### POST / body

```json
[
  { "length": 10, "quantity": 1 },
  { "length": 20, "quantity": 2 }
]
```

### Response

```json
[
  {
    "location_id": "42b8f068-2d13-4ed1-8eec-c98f1eef0850",
    "listing_ids": ["b9bbe25f-5679-4917-bd7b-1e19c464f3a8"],
    "total_price_in_cents": 1005
  },
  {
    "location_id": "507628b8-163e-4e22-a6a3-6a16f8188928",
    "listing_ids": ["e7d59481-b804-4565-b49b-d5beb7aec350"],
    "total_price_in_cents": 1088
  }
  // ... exactly one result per location, sorted by price asc
]
```

Sorted by `total_price_in_cents` ascending. One (cheapest) result per **location**.

---

## How it works 

1. **Normalize & group** listings by `location_id` at boot.
2. Convert the request into:
   - `demand_by_length` (e.g., `{20: 2, 10: 1}`)
   - `lengths_desc` (e.g., `[20, 10]`)
   - `need_vector` (e.g., `[2, 1]`)
3. For each **listing** we consider both orientations:
   - Orientation A: `max_vehicle_length = length`, `lanes = width / 10`
   - Orientation B: `max_vehicle_length = width`,  `lanes = length / 10`
   - If `lanes < 1`, discard.
4. **Allocation vectors** per listing/orientation:
   - Generate count vectors (e.g., `[1,1,0]`) up to the requested need.
   - Keep only those that pass **true lengthwise feasibility** via `vector_fits?`, which tries to partition the requested items into `lanes` bins each with capacity `max_vehicle_length` feet (tiny backtracking with memoization).
5. **Need‑state DP across listings** (each listing used at most once):
   - State = remaining `need_vector`. For each listing vector `v`, transition with cost `+ price` to `new_need = max(need - v, 0)`.
   - Keep the minimal price per state; reconstruct the set when reaching the all‑zero need.
6. Emit the cheapest set for that location. Repeat for all locations. Sort globally by price.

## Errors & validation

The API returns `400 Bad Request` when:
- Body is not a JSON array.
- Items are missing numeric fields (`length`, `quantity`) or `quantity < 0`.
- (Project constraint) Sum of quantities > 5.

On unexpected errors, the API returns `500` with `{ "error": "Internal Server Error" }`.

---

## Running locally

### Ruby

```bash
bundle install
ruby app.rb

# In another shell
curl -s -X POST http://localhost:4567/   -H 'Content-Type: application/json'   -d '[{"length":10,"quantity":1},{"length":20,"quantity":2}]' | jq .
```

### Docker

```bash
docker build -t storage-search-api .
docker run -p 8080:8080 -e PORT=8080 storage-search-api

# In another shell
curl -s -X POST http://localhost:8080/   -H 'Content-Type: application/json'   -d '[{"length":10,"quantity":1},{"length":20,"quantity":2}]' | jq .
```

---

## Configuration

Environment variables:

- `PORT` — HTTP port (default `4567`).
- `LISTINGS_PATH` — path to `listings.json` (default: `./listings.json`).

---

## Project layout

```
.
├── app.rb
├── config.ru
├── config/
│   └── puma.rb
├── Dockerfile
├── Gemfile
├── Procfile
├── README.md
└── listings.json       # sample data
```