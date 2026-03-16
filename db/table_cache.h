// Copyright (c) 2011 The LevelDB Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file. See the AUTHORS file for names of contributors.
//
// Thread-safe (provides internal synchronization)

#ifndef STORAGE_LEVELDB_DB_TABLE_CACHE_H_
#define STORAGE_LEVELDB_DB_TABLE_CACHE_H_

#include <atomic>
#include <cstdint>
#include <string>
#include <vector>

#include "db/dbformat.h"
#include "leveldb/cache.h"
#include "leveldb/table.h"
#include "port/port.h"

namespace leveldb {

class Env;

class TableCache {
 public:
  TableCache(const std::string& dbname, const Options& options, int entries);

  TableCache(const TableCache&) = delete;
  TableCache& operator=(const TableCache&) = delete;

  ~TableCache();

  // Return an iterator for the specified file number (the corresponding
  // file length must be exactly "file_size" bytes).  If "tableptr" is
  // non-null, also sets "*tableptr" to point to the Table object
  // underlying the returned iterator, or to nullptr if no Table object
  // underlies the returned iterator.  The returned "*tableptr" object is owned
  // by the cache and should not be deleted, and is valid for as long as the
  // returned iterator is live.
  Iterator* NewIterator(const ReadOptions& options, uint64_t file_number,
                        uint64_t file_size, Table** tableptr = nullptr);

  // Multi-disk (Stage4): Like NewIterator(), but uses the provided
  // replica disk list to choose which physical copy to open.
  Iterator* NewIteratorWithReplicas(const ReadOptions& options,
                                  uint64_t file_number, uint64_t file_size,
                                  const std::vector<uint32_t>* replica_disks,
                                  Table** tableptr = nullptr);

  // If a seek to internal key "k" in specified file finds an entry,
  // call (*handle_result)(arg, found_key, found_value).
  Status Get(const ReadOptions& options, uint64_t file_number,
             uint64_t file_size, const Slice& k, void* arg,
             void (*handle_result)(void*, const Slice&, const Slice&));

  // Multi-disk (Stage4): Prefer opening the table from one of the
  // specified replica disks (disk ids are indices into Options::data_dirs).
  // When replica_disks is nullptr/empty, TableCache falls back to a
  // deterministic placement-derived search order.
  Status GetWithReplicas(const ReadOptions& options, uint64_t file_number,
                        uint64_t file_size, const Slice& k, void* arg,
                        void (*handle_result)(void*, const Slice&, const Slice&),
                        const std::vector<uint32_t>* replica_disks);

  // Evict any entry for the specified file number
  void Evict(uint64_t file_number);

 private:
  Status FindTable(uint64_t file_number, uint64_t file_size,
                   const std::vector<uint32_t>* replica_disks,
                   Cache::Handle**);


  Env* const env_;
  const std::string dbname_;
  const Options& options_;
  Cache* cache_;

  // Multi-disk (Stage4): in-flight point lookups and long-lived iterators
  // per data dir. This lets concurrent scans bias toward less-loaded
  // replicas.
  std::vector<std::atomic<uint64_t>> read_inflight_;

  // Rotating tie-breaker for choosing among equally loaded replicas.
  std::atomic<uint64_t> open_ticket_;
};

}  // namespace leveldb

#endif  // STORAGE_LEVELDB_DB_TABLE_CACHE_H_
