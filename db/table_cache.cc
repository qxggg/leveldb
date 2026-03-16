// Copyright (c) 2011 The LevelDB Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file. See the AUTHORS file for names of contributors.

#include "db/table_cache.h"

#include <algorithm>
#include <cassert>
#include <cstdint>
#include <vector>

#include "db/filename.h"
#include "leveldb/env.h"
#include "leveldb/table.h"
#include "util/coding.h"
#include "util/logging.h"

namespace leveldb {

namespace {
constexpr uint32_t kMetaDiskId = 0xFFFFFFFFu;

struct TableAndFile {
  RandomAccessFile* file = nullptr;
  Table* table = nullptr;
  uint32_t disk_id = kMetaDiskId;
};

static void DeleteEntry(const Slice& /*key*/, void* value) {
  TableAndFile* tf = reinterpret_cast<TableAndFile*>(value);
  delete tf->table;
  delete tf->file;
  delete tf;
}

struct IteratorCleanupState {
  Cache* cache = nullptr;
  Cache::Handle* handle = nullptr;
  std::atomic<uint64_t>* inflight = nullptr;
};

static void CleanupIteratorHandle(void* arg1, void* /*arg2*/) {
  IteratorCleanupState* state =
      reinterpret_cast<IteratorCleanupState*>(arg1);
  if (state->inflight != nullptr) {
    state->inflight->fetch_sub(1, std::memory_order_relaxed);
  }
  state->cache->Release(state->handle);
  delete state;
}

static inline void EncodeCacheKey(char* dst12, uint64_t file_number,
                                  uint32_t disk_id) {
  EncodeFixed64(dst12, file_number);
  EncodeFixed32(dst12 + 8, disk_id);
}

}  // namespace

TableCache::TableCache(const std::string& dbname, const Options& options,
                       int entries)
    : env_(options.env),
      dbname_(dbname),
      options_(options),
      cache_(NewLRUCache(entries)),
      read_inflight_(options.data_dirs.size()),
      open_ticket_(0) {
  for (auto& a : read_inflight_) {
    a.store(0, std::memory_order_relaxed);
  }
}

TableCache::~TableCache() { delete cache_; }

Status TableCache::FindTable(uint64_t file_number, uint64_t file_size,
                             const std::vector<uint32_t>* replica_disks,
                             Cache::Handle** handle) {
  // Build candidate disk list:
  //  1) Prefer explicit replicas if provided.
  //  2) Else derive replicas deterministically (file_number % N, pick R).
  //  3) If still not found, fall back to scanning all data dirs in a
  //     deterministic order.
  //  4) Finally, try the meta dir (dbname_).
  std::vector<uint32_t> candidates;
  candidates.reserve(8);

  auto push_unique = [&](uint32_t d) {
    if (std::find(candidates.begin(), candidates.end(), d) != candidates.end())
      return;
    candidates.push_back(d);
  };

  const bool md_enabled = options_.enable_multi_disk && !options_.data_dirs.empty();
  const size_t n = options_.data_dirs.size();
  const size_t start = (n == 0) ? 0 : static_cast<size_t>(file_number % n);
  const size_t want = (md_enabled ? static_cast<size_t>(options_.replication_factor) : 0);

  if (md_enabled) {
    const bool have_explicit_replicas =
        (replica_disks != nullptr && !replica_disks->empty());

    if (have_explicit_replicas) {
      for (uint32_t d : *replica_disks) {
        if (d < n) push_unique(d);
      }
    } else if (want > 0) {
      for (size_t i = 0; i < n && candidates.size() < std::min(want, n); ++i) {
        push_unique(static_cast<uint32_t>((start + i) % n));
      }

      // Backward-compatible fallback when we do not have manifest-provided
      // replica metadata yet: scan all data dirs in a deterministic order.
      for (size_t i = 0; i < n; ++i) {
        push_unique(static_cast<uint32_t>((start + i) % n));
      }
    }

    // Load-aware order among the current candidate set. For equal-load
    // replicas, rotate the candidate order so concurrent scans do not keep
    // drifting to the lowest-numbered disk.
    if (candidates.size() > 1) {
      const size_t rot = static_cast<size_t>(
          (file_number + open_ticket_.fetch_add(1, std::memory_order_relaxed)) %
          candidates.size());
      if (rot != 0) {
        std::rotate(candidates.begin(), candidates.begin() + rot,
                    candidates.end());
      }
    }
    if (candidates.size() > 1 && !read_inflight_.empty()) {
      std::stable_sort(candidates.begin(), candidates.end(),
                       [&](uint32_t a, uint32_t b) {
                         const uint64_t la =
                             (a < read_inflight_.size())
                                 ? read_inflight_[a].load(
                                       std::memory_order_relaxed)
                                 : 0;
                         const uint64_t lb =
                             (b < read_inflight_.size())
                                 ? read_inflight_[b].load(
                                       std::memory_order_relaxed)
                                 : 0;
                         if (la != lb) return la < lb;
                         return false;
                       });
    }
  }

  // Always include meta dir last.
  push_unique(kMetaDiskId);

  Status last_status = Status::NotFound("table file not found");

  for (uint32_t disk_id : candidates) {
    // Cache key is (file_number, disk_id) so different replicas can be used
    // concurrently for load balancing.
    char keybuf[12];
    EncodeCacheKey(keybuf, file_number, disk_id);
    Slice key(keybuf, sizeof(keybuf));

    *handle = cache_->Lookup(key);
    if (*handle != nullptr) {
      return Status::OK();
    }

    // Resolve directory for this disk.
    const std::string* dirp = nullptr;
    std::string meta_dir;
    if (disk_id == kMetaDiskId) {
      meta_dir = dbname_;
      dirp = &meta_dir;
    } else if (disk_id < n) {
      dirp = &options_.data_dirs[disk_id];
    } else {
      continue;
    }

    RandomAccessFile* file = nullptr;
    Table* table = nullptr;

    // Try modern .ldb first.
    std::string fname = TableFileName(*dirp, file_number);
    Status s = env_->NewRandomAccessFile(fname, &file);
    if (!s.ok()) {
      // Then legacy .sst.
      std::string old_fname = SSTTableFileName(*dirp, file_number);
      if (env_->NewRandomAccessFile(old_fname, &file).ok()) {
        fname = old_fname;
        s = Status::OK();
      }
    }
    if (s.ok()) {
      s = Table::Open(options_, file, file_size, &table);
    }

    if (s.ok()) {
      TableAndFile* tf = new TableAndFile;
      tf->file = file;
      tf->table = table;
      tf->disk_id = disk_id;

      *handle = cache_->Insert(key, tf, 1, &DeleteEntry);

      return s;
    }

    // Cleanup and try next disk. Useful when one replica is missing/corrupt.
    assert(table == nullptr);
    delete file;
    last_status = s;
  }

  return last_status;
}

Iterator* TableCache::NewIterator(const ReadOptions& options,
                                  uint64_t file_number, uint64_t file_size,
                                  Table** tableptr) {
  return NewIteratorWithReplicas(options, file_number, file_size, nullptr,
                                 tableptr);
}

Iterator* TableCache::NewIteratorWithReplicas(
    const ReadOptions& options, uint64_t file_number, uint64_t file_size,
    const std::vector<uint32_t>* replica_disks, Table** tableptr) {
  if (tableptr != nullptr) {
    *tableptr = nullptr;
  }

  Cache::Handle* handle = nullptr;
  Status s = FindTable(file_number, file_size, replica_disks, &handle);
  if (!s.ok()) {
    return NewErrorIterator(s);
  }

  TableAndFile* tf = reinterpret_cast<TableAndFile*>(cache_->Value(handle));
  Table* table = tf->table;

  std::atomic<uint64_t>* inflight = nullptr;
  if (tf->disk_id != kMetaDiskId && tf->disk_id < read_inflight_.size()) {
    inflight = &read_inflight_[tf->disk_id];
    inflight->fetch_add(1, std::memory_order_relaxed);
  }

  Iterator* result = table->NewIterator(options);
  IteratorCleanupState* cleanup = new IteratorCleanupState;
  cleanup->cache = cache_;
  cleanup->handle = handle;
  cleanup->inflight = inflight;
  result->RegisterCleanup(&CleanupIteratorHandle, cleanup, nullptr);
  if (tableptr != nullptr) {
    *tableptr = table;
  }
  return result;
}

Status TableCache::Get(const ReadOptions& options, uint64_t file_number,
                       uint64_t file_size, const Slice& k, void* arg,
                       void (*handle_result)(void*, const Slice&,
                                             const Slice&)) {
  return GetWithReplicas(options, file_number, file_size, k, arg, handle_result,
                         nullptr);
}

Status TableCache::GetWithReplicas(
    const ReadOptions& options, uint64_t file_number, uint64_t file_size,
    const Slice& k, void* arg,
    void (*handle_result)(void*, const Slice&, const Slice&),
    const std::vector<uint32_t>* replica_disks) {
  Cache::Handle* handle = nullptr;
  Status s = FindTable(file_number, file_size, replica_disks, &handle);
  if (s.ok()) {
    TableAndFile* tf = reinterpret_cast<TableAndFile*>(cache_->Value(handle));
    const uint32_t disk_id = tf->disk_id;

    if (disk_id != kMetaDiskId && disk_id < read_inflight_.size()) {
      read_inflight_[disk_id].fetch_add(1, std::memory_order_relaxed);
    }

    s = tf->table->InternalGet(options, k, arg, handle_result);

    if (disk_id != kMetaDiskId && disk_id < read_inflight_.size()) {
      read_inflight_[disk_id].fetch_sub(1, std::memory_order_relaxed);
    }

    cache_->Release(handle);
  }
  return s;
}

void TableCache::Evict(uint64_t file_number) {
  // Evict all cached replicas for this file number.
  const size_t n = options_.data_dirs.size();

  char keybuf[12];
  for (uint32_t d = 0; d < n; ++d) {
    EncodeCacheKey(keybuf, file_number, d);
    cache_->Erase(Slice(keybuf, sizeof(keybuf)));
  }
  EncodeCacheKey(keybuf, file_number, kMetaDiskId);
  cache_->Erase(Slice(keybuf, sizeof(keybuf)));
}

}  // namespace leveldb
