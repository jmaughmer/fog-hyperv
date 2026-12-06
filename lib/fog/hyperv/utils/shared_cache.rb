# frozen_string_literal: true

# Process-scoped read-sharing: fresh answers ride the store, nil (a failed
# read) never enters it, expiry re-asks. Entries are stored with their own
# ttl so a write can sweep everything stale, and both the write and the
# read hand across deep copies — one consumer mutating a cached row must
# not rewrite the store another consumer reads.
module Fog::Hyperv::Utils::SharedCache
  private

  def shared_endpoint_cache(key, ttl)
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    hit = Fog::Hyperv::Utils::WinrmIdentity.host_identity_mutex.synchronize do
      entry = Fog::Hyperv::Utils::WinrmIdentity.host_identity_cache[key]
      entry && entry[:at] + ttl > now ? [true, deep_dup_cache_value(entry[:value])] : [false, nil]
    end
    return hit[1] if hit[0]

    value = yield
    return value if value.nil?

    store_shared_endpoint_cache(key, value, ttl)
    deep_dup_cache_value(value)
  end

  def store_shared_endpoint_cache(key, value, ttl)
    write_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Fog::Hyperv::Utils::WinrmIdentity.host_identity_mutex.synchronize do
      store = Fog::Hyperv::Utils::WinrmIdentity.host_identity_cache
      store.delete_if { |_k, entry| entry[:at] + entry[:ttl] <= write_now }
      if store.size >= Fog::Hyperv::Utils::WinrmIdentity::HOST_IDENTITY_CACHE_MAX && !store.key?(key)
        oldest_key, = store.min_by { |_k, entry| entry[:at] }
        store.delete(oldest_key)
      end
      store[key] = { value: deep_dup_cache_value(value), at: write_now, ttl: ttl }
    end
  end

  def deep_dup_cache_value(obj)
    case obj
    when Hash then obj.transform_values { |v| deep_dup_cache_value(v) }
    when Array then obj.map { |v| deep_dup_cache_value(v) }
    when String then obj.dup
    else obj
    end
  end
end
