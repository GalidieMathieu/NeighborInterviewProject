# app.rb
# API that finds the cheapest set of listings (per location)
# that can store all requested vehicles. Uses SUBSET SEARCH (no recursion).
#
# Assumptions:
# - Vehicle width is always 10ft.
# - Listing length/width are multiples of 10.
# - Sum of requested quantities <= 5.

require 'sinatra'
require 'json'

set :server, :puma
set :port, (ENV['PORT'] || 4567).to_i

# --------------------------- Boot & global data ---------------------------

LISTINGS_PATH = ENV['LISTINGS_PATH'] || File.join(__dir__, 'listings.json')

# Safe loader: never crash on boot; log on failure (keep server up).
begin
  LISTINGS = JSON.parse(File.read(LISTINGS_PATH))
rescue => e
  warn "[BOOT][WARN] listings.json load failed: #{e.class}: #{e.message}"
  warn e.backtrace.first(5).join("\n") if e.backtrace
  LISTINGS = [] # Keep server running; we'll just return no results.
end

# Normalize numeric fields once and pre-group by location for speed
NORMALIZED_LISTINGS =
  LISTINGS.map { |l| l.merge(
    'length' => l['length'].to_i,
    'width'  => l['width'].to_i,
    'price_in_cents' => l['price_in_cents'].to_i
  ) }.freeze

LISTINGS_BY_LOCATION = NORMALIZED_LISTINGS.group_by { |l| l['location_id'] }.freeze

# Centralized error handler: never crash; always return JSON.
error do
  content_type :json
  e = env['sinatra.error']
  warn "[500][ERR] #{e.class}: #{e.message}"
  warn e.backtrace.first(10).join("\n") if e.backtrace
  status 500
  { error: 'Internal Server Error' }.to_json
end

# Friendly 404 for unknown routes.
not_found do
  content_type :json
  status 404
  { error: 'Route not found', hint: 'Use POST / with a JSON array body.' }.to_json
end

# Handle Get Error.
get '/' do
  content_type :json
  {
    status: 'ok',
    hint:   'POST a JSON array of vehicles to /',
    example: [
      { length: 10, quantity: 1 },
      { length: 20, quantity: 2 }
    ]
  }.to_json
end

# ------------------------------ HTTP API ---------------------------------

post '/' do
  content_type :json

  begin
    vehicles = JSON.parse(request.body.read.to_s)
  rescue JSON::ParserError
    halt 400, { error: 'Invalid JSON' }.to_json
  end

  unless vehicles.is_a?(Array)
    halt 400, { error: 'Body must be a JSON array' }.to_json
  end

  valid = true
  vehicles.each do |v|
    ok = v.is_a?(Hash) &&
         v['length'].is_a?(Numeric) &&
         v['quantity'].is_a?(Numeric) &&
         v['quantity'] >= 0
    valid = false unless ok
  end
  unless valid
    halt 400, { error: 'Each item must have numeric "length" and non-negative "quantity"' }.to_json
  end

  # TODO to keep?
  total_qty = 0
  vehicles.each { |v| total_qty += v['quantity'].to_i }
  if total_qty > 5
    halt 400, { error: 'Total vehicles quantity must be <= 5' }.to_json
  end

  results = find_storage_options(vehicles)
  results.to_json
end

# --------------------------- Core search (per request) ---------------------------
#
# find_storage_options(vehicles: Array<Hash>) -> Array<Hash>
# Parameters:
#   - vehicles: array of { 'length' : Integer, 'quantity' : Integer }
# Steps:
#   1) For each location:
#        a) Solve cheapest combination that covers demand.
#        b) Append { location_id, listing_ids, total_price_in_cents }.
#        c) If any error occurs for that location, log it and continue.
#   2) Sort results by total_price_in_cents ascending (tie-break by location_id for determinism).
#
# Example :
#  # ----------
#  Input:
#    vehicles = [{ 'length' => 20, 'quantity' => 2 }]
#  Output:
#    [
#      { location_id: 'loc-1', listing_ids: ['L3'], total_price_in_cents: 1157 },
#      { location_id: 'loc-2', listing_ids: ['L8','L9'], total_price_in_cents: 1420 }
#    ]
def find_storage_options(vehicles)
  grouped_by_location = LISTINGS_BY_LOCATION
  results = []

  grouped_by_location.each do |location_id, listings|
    begin
      chosen_listings = cheapest_combo_for_location(listings, vehicles)
      next unless chosen_listings

      results << {
        location_id: location_id,
        listing_ids: chosen_listings.map { |l| l['id'] },
        total_price_in_cents: chosen_listings.sum { |l| l['price_in_cents'].to_i }
      }
    rescue => e
      warn "[LOCATION][WARN] #{location_id} failed: #{e.class}: #{e.message}"
      warn e.backtrace.first(8).join("\n") if e.backtrace
      next
    end
  end

  results.sort_by { |r| [r[:total_price_in_cents], r[:location_id]] }
end

# --------------------------- Demand utilities ---------------------------
#
# demand_map(vehicles: Array<Hash>) -> Hash{ length(Integer) => quantity(Integer) }
# Parameters:
#   - vehicles: request items (length, quantity)
# Steps:
#   1) Sum quantities per length.
#   2) Drop non-positive quantities.
#
# Example :
#  # ----------
#  Input:
#    [{ 'length' => 20, 'quantity' => 2 }, { 'length' => 10, 'quantity' => 0 }]
#  Output:
#    { 20 => 2 }
def demand_map(vehicles)
  demand = Hash.new(0)
  vehicles.each { |v| demand[v['length'].to_i] += v['quantity'].to_i }
  demand.delete_if { |_, q| q <= 0 }
  demand
end

# --------------------------- Orientation helpers ---------------------------
#
# orientations(listing: Hash) -> Array<Hash{ max_len: Integer, cap: Integer }>
# Parameters:
#   - listing: one listing with 'length', 'width'
# Steps:
#   1) Orientation A: cars lengthwise → max_len = length,  cap = width / 10
#   2) Orientation B: cars widthwise  → max_len = width,   cap = length / 10
#   3) Keep only orientations with cap >= 1 (≥1 lane across).
#
# Example :
#  # ----------
#  Input:
#    { 'length' => 40, 'width' => 20 }
#  Output:
#    [ { max_len: 40, cap: 2 }, { max_len: 20, cap: 4 } ]
def orientations(listing)
  len = listing['length'].to_i
  wid = listing['width'].to_i
  out = []
  out << { max_len: len, cap: (wid / 10) } if (wid / 10) >= 1
  out << { max_len: wid, cap: (len / 10) } if (len / 10) >= 1
  out
end

# --------------------------- Listing prefilter ---------------------------
#
# useful_listing(listing: Hash, demand_by_length: Hash) -> Boolean
# Parameters:
#   - listing: one listing
#   - demand_by_length: { length => qty }
# Steps:
#   1) If any requested length ≤ max_len in any orientation, return true.
#   2) Else false.
#
# Example :
#  # ----------
#  Input:
#    listing = { 'length'=>10,'width'=>40 }, demand = { 20 => 2 }
#  Output:
#    true   # rotate: max_len=40 (fits 20), cap=1
def useful_listing(listing, demand_by_length)
  requested_lengths = demand_by_length.keys
  orientations(listing).any? do |ori|
    requested_lengths.any? { |needed_len| needed_len <= ori[:max_len] }
  end
end

# ------------------------ Lengthwise Packing Feasibility ------------------------
#
# can_partition_into_bins(
#   items: Array<Integer>,
#   bins:  Integer,
#   cap:   Integer
# ) -> Boolean
# Parameters:
#   - items: vehicle lengths (feet), e.g., [35, 35, 10]
#   - bins : lane count across (e.g., width/10 or length/10)
#   - cap  : per-lane LENGTH capacity (feet)
# Steps:
#   1) Quick fails:
#        - bins <= 0, items empty
#        - sum(items) > bins * cap
#        - max(items)  > cap
#   2) Sort items DESC; backtrack placing each into any lane with enough remaining.
#   3) Symmetry prune (skip lanes with equal remaining capacity).
#   4) Memoize by (next-item-index, sorted remaining capacities).
#
# Example :
#  # ----------
#  Input:
#    items=[20,20], bins=1, cap=40   → true   (20+20=40 in one lane)
#    items=[30,30], bins=1, cap=40   → false  (60>40)
def can_partition_into_bins(items, bins, cap)
  return false if bins <= 0
  return false if items.empty?
  return false if items.sum > bins * cap
  max_item = items.max
  return false if max_item && max_item > cap

  items = items.sort.reverse
  remaining = Array.new(bins, cap)

  memo = {}
  dfs = lambda do |idx|
    return true if idx == items.length
    key = [idx, remaining.sort] # Array key; sorts kill lane permutations
    return memo[key] if memo.key?(key)

    need = items[idx]
    last = nil
    remaining.each_with_index do |r, i|
      next if r < need
      next if r == last
      remaining[i] -= need
      if dfs.call(idx + 1)
        memo[key] = true
        remaining[i] += need
        return true
      end
      remaining[i] += need
      last = r
    end

    memo[key] = false
    false
  end

  dfs.call(0)
end

# ------------------------------ Vector Feasibility ------------------------------
#
# vector_fits?(
#   vec:           Array<Integer>,
#   lengths_desc:  Array<Integer>,
#   bins:          Integer,
#   cap:           Integer
# ) -> Boolean
# Parameters:
#   - vec          : allocation counts per requested length (same order as lengths_desc)
#   - lengths_desc : requested lengths in DESC order (e.g., [30, 20, 10])
#   - bins         : number of parallel lanes across
#   - cap          : per-lane LENGTH capacity in feet
# Steps:
#   1) Expand vec → flat list of item lengths.
#   2) Reject empty allocations.
#   3) Use can_partition_into_bins(items, bins, cap) for true lengthwise feasibility.
#
# Example :
#  # ----------
#  Input:
#    lengths_desc=[20], vec=[2], bins=1, cap=40  → true
def vector_fits?(vec, lengths_desc, bins, cap)
  items = []
  vec.each_with_index { |count, i| count.times { items << lengths_desc[i] } }
  return false if items.empty?
  can_partition_into_bins(items, bins, cap)
end

# --------------------------- Subset Search solver ---------------------------
#
# generate_allocation_vectors(
#   lengths_desc: Array<Integer>,
#   need_upper_bounds: Array<Integer>,
#   max_vehicle_length: Integer,
#   capacity: Integer
# ) -> Array<Array<Integer>>
# Parameters:
#   - lengths_desc: requested lengths in descending order (e.g., [30, 20, 10])
#   - need_upper_bounds: max we could ever need per length in same order (e.g., [1,2,1])
#   - max_vehicle_length: orientation constraint (max allowed vehicle length)
#   - capacity: how many 10ft-wide vehicles fit across the other side (lane count)
# Steps:
#   1) Find indexes where length <= max_vehicle_length.
#   2) Start with [0,...,0]; for each eligible index i:
#        - extend vectors by taking t = 0..need_upper_bounds[i] of that length.
#   3) Remove the all-zero vector; remove duplicates.
#   4) Filter with true lengthwise packing:
#        - vector_fits?(vec, lengths_desc, capacity, max_vehicle_length)
#
# Example :
#  # ----------
#  Input:
#    lengths_desc=[20], need_upper_bounds=[2], max_vehicle_length=40, capacity=1
#  Walkthrough:
#    - candidates: [1], [2]
#    - both pack into one 40ft lane → keep both
#  Output:
#    [[1],[2]]
def generate_allocation_vectors(lengths_desc, need_upper_bounds, max_vehicle_length, capacity)
  return [] if capacity <= 0

  eligible_idx = []
  i = 0
  while i < lengths_desc.size
    eligible_idx << i if lengths_desc[i] <= max_vehicle_length
    i += 1
  end
  return [] if eligible_idx.empty?

  vectors = [Array.new(lengths_desc.size, 0)] # start with a single zero vector

  eligible_idx.each do |idx|
    next_vectors = []

    vectors.each do |vec|
      limit = need_upper_bounds[idx]
      t = 0
      while t <= limit
        new_vec = vec.dup
        new_vec[idx] += t
        next_vectors << new_vec
        t += 1
      end
    end

    vectors = next_vectors
  end

  # remove all-zero vector
  vectors.reject! { |v| v.all?(&:zero?) }

  # SAFETY: no counts for lengths exceeding max_vehicle_length
  vectors.reject! do |v|
    bad = false
    j = 0
    while j < v.length
      if v[j] > 0 && lengths_desc[j] > max_vehicle_length
        bad = true
        break
      end
      j += 1
    end
    bad
  end

  # keep only vectors that actually pack in this orientation
  vectors.select! { |v| vector_fits?(v, lengths_desc, capacity, max_vehicle_length) }

  # uniq by content
  seen = {}
  uniq = []
  vectors.each do |v|
    key = v.join(',')
    next if seen[key]
    seen[key] = true
    uniq << v
  end
  uniq
end

# --------------------------- Need-State DP solver ---------------------------
#
# min_cost_by_need(
#   listing_infos: Array<Hash>,
#   lengths_desc:  Array<Integer>,
#   need_vector:   Array<Integer>
# ) -> Array<Hash> | nil
# Parameters:
#   - listing_infos : [{
#       id: String,
#       price_cents: Integer,
#       vectors: Array<Array<Integer>>,  # per-listing feasible allocations
#       raw: Hash                        # original listing
#     }, ...]
#   - lengths_desc  : requested lengths (desc), e.g., [30, 20, 10]
#   - need_vector   : counts per length, e.g., [2, 1, 0]
# Steps:
#   1) dp = { need_vector => 0 }; parent = {} for reconstruction.
#   2) For each listing (once):
#        - newdp = dp (skip option).
#        - For each (need, cost) in dp and each vec in listing.vectors:
#            new_need[j] = max(need[j] - vec[j], 0)
#            new_cost    = cost + listing.price_cents
#            keep min cost; record parent[[i,new_need]] = [need, listing]
#        - dp = newdp
#   3) If zero vector present, backtrack via parent to get chosen listings; else nil.
#
# Example :
#  # ----------
#  Input:
#    need=[1,1]; A:900 [[1,1]]; B:500 [[1,0]]; C:600 [[0,1]]
#  Output:
#    [A.raw]   # cost 900 beats B+C=1100
def min_cost_by_need(listing_infos, lengths_desc, need_vector)
  zero = Array.new(lengths_desc.size, 0)
  dp = { need_vector => 0 }
  parent = {} # parent[[i, new_need]] = [prev_need, listing_infos[i]]

  listing_infos.each_with_index do |li, i|
    newdp = dp.dup
    dp.each do |need, cost|
      li[:vectors].each do |vec|
        new_need = Array.new(need.length, 0)
        j = 0
        while j < need.length
          diff = need[j] - vec[j]
          new_need[j] = (diff > 0) ? diff : 0
          j += 1
        end
        new_cost = cost + li[:price_cents]
        if !newdp.key?(new_need) || new_cost < newdp[new_need]
          newdp[new_need] = new_cost
          parent[[i, new_need]] = [need, li]
        end
      end
    end
    dp = newdp
  end

  return nil unless dp.key?(zero)

  chosen = []
  i = listing_infos.length - 1
  need = zero
  while i >= 0
    key = [i, need]
    if parent.key?(key)
      prev_need, li = parent[key]
      chosen << li[:raw]
      need = prev_need
    end
    i -= 1
  end

  chosen.reverse
end

# --------------------------- Per-location solver ---------------------------
#
# cheapest_combo_for_location(
#   listings_at_location: Array<Hash>,
#   vehicles_requested:   Array<Hash>
# ) -> Array<Hash> | nil
# Parameters:
#   - listings_at_location : listings for one location
#   - vehicles_requested   : [{ 'length' => Integer, 'quantity' => Integer }, ...]
# Steps:
#   1) Build demand: demand_map → lengths_desc (desc) → need_vector (counts).
#   2) Filter to “useful” listings (can host at least one requested length); sort by price asc.
#   3) For each kept listing:
#        - For both orientations, generate feasible vectors (generate_allocation_vectors),
#          which internally enforce true lengthwise packing.
#        - Drop listings with no vectors.
#   4) Run Need-State DP (min_cost_by_need) to pick an optimal set (each listing used at most once).
#   5) Return chosen listing objects (or nil if infeasible).
#
# Example :
#  # ----------
#  Input:
#    vehicles_requested = [{ 'length' => 20, 'quantity' => 2 }]
#  Walkthrough:
#    - 10x40 (rotated) → max_len=40, cap=1 → vectors [[2]] (20+20=40 in one lane)
#    - DP picks cheapest listing(s) that achieve [0] need.
#
#  Output:
#    [raw(listing ...)]
def cheapest_combo_for_location(listings_at_location, vehicles_requested)
  demand_by_length = demand_map(vehicles_requested)
  return nil if demand_by_length.empty?

  lengths_desc = demand_by_length.keys.sort.reverse
  need_vector  = lengths_desc.map { |len| demand_by_length[len] }

  useful = listings_at_location.select { |l| useful_listing(l, demand_by_length) }
  useful.sort_by! { |l| l['price_in_cents'].to_i }
  return nil if useful.empty?

  listing_infos = []
  useful.each do |listing|
    vectors = []
    orientations(listing).each do |ori|
      vs = generate_allocation_vectors(lengths_desc, need_vector, ori[:max_len], ori[:cap])
      vectors.concat(vs)
    end

    seen = {}
    uniq_vectors = []
    vectors.each do |v|
      key = v.join(',')
      next if seen[key]
      seen[key] = true
      uniq_vectors << v
    end
    next if uniq_vectors.empty?

    listing_infos << {
      id:          listing['id'],
      price_cents: listing['price_in_cents'].to_i,
      vectors:     uniq_vectors,
      raw:         listing
    }
  end

  return nil if listing_infos.empty?

  min_cost_by_need(listing_infos, lengths_desc, need_vector)
end
