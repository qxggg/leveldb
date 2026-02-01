// multidisk_stage4_smoke_main.cc
// Stage 4 smoke test (single process, single LevelDB instance, multi-disk):
//   1) Stage3: SST 直接落到 data_dirs，replication_factor>1 时复制后再发布
//   2) Stage4: 每个逻辑 SST 的 replica disk 列表会写入 MANIFEST（VersionEdit）
//   3) 读取时 TableCache 优先在 replica 列表里选磁盘（并支持 load-aware 打开）
//
// 编译：把这个文件加入 CMakeLists.txt 生成一个可执行文件即可。

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <string>
#include <vector>

#include "db/log_reader.h"
#include "db/version_edit.h"
#include "leveldb/db.h"
#include "leveldb/env.h"
#include "leveldb/options.h"
#include "leveldb/status.h"

namespace {

static inline bool EndsWith(const std::string& s, const std::string& suffix) {
  return s.size() >= suffix.size() &&
         s.compare(s.size() - suffix.size(), suffix.size(), suffix) == 0;
}

static inline void CheckOK(const leveldb::Status& s, const char* what) {
  if (!s.ok()) {
    std::cerr << "[FAIL] " << what << ": " << s.ToString() << "\n";
    std::abort();
  }
}

static void PrintDir(leveldb::Env* env, const std::string& dir,
                     const char* title) {
  std::vector<std::string> files;
  leveldb::Status s = env->GetChildren(dir, &files);
  if (!s.ok()) {
    std::cerr << "[WARN] GetChildren(" << dir << ") failed: " << s.ToString()
              << "\n";
    return;
  }
  std::sort(files.begin(), files.end());
  std::cerr << title << " (" << dir << "):\n";
  for (const auto& f : files) {
    std::cerr << "  " << f << "\n";
  }
}

static int ListSST(leveldb::Env* env, const std::string& dir,
                   std::vector<std::string>* out) {
  out->clear();
  std::vector<std::string> files;
  leveldb::Status s = env->GetChildren(dir, &files);
  if (!s.ok()) return -1;
  for (const auto& f : files) {
    if (EndsWith(f, ".ldb") || EndsWith(f, ".sst")) out->push_back(f);
  }
  std::sort(out->begin(), out->end());
  return static_cast<int>(out->size());
}

static bool HasIntersection(const std::vector<std::string>& a,
                            const std::vector<std::string>& b) {
  size_t i = 0, j = 0;
  while (i < a.size() && j < b.size()) {
    if (a[i] == b[j]) return true;
    if (a[i] < b[j]) {
      ++i;
    } else {
      ++j;
    }
  }
  return false;
}

static uint64_t ParseFileNumber(const std::string& filename) {
  // Expect something like "000024.ldb" / "000024.sst"
  size_t i = 0;
  while (i < filename.size() && filename[i] == '0') ++i;
  size_t j = i;
  while (j < filename.size() && filename[j] >= '0' && filename[j] <= '9') ++j;
  if (j == i) return 0;
  return std::stoull(filename.substr(i, j - i));
}

static std::string TrimCurrent(const std::string& s) {
  std::string out = s;
  while (!out.empty() && (out.back() == '\n' || out.back() == '\r')) {
    out.pop_back();
  }
  return out;
}

class ManifestReporter : public leveldb::log::Reader::Reporter {
 public:
  void Corruption(size_t bytes, const leveldb::Status& status) override {
    std::cerr << "[MANIFEST] corruption bytes=" << bytes
              << " status=" << status.ToString() << "\n";
  }
};

static void DumpReplicaFromManifest(leveldb::Env* env, const std::string& meta,
                                   uint64_t target_file) {
  std::string current;
  leveldb::Status s = ReadFileToString(env, meta + "/CURRENT", &current);
  CheckOK(s, "ReadFileToString(CURRENT)");
  const std::string manifest_name = TrimCurrent(current);
  const std::string manifest_path = meta + "/" + manifest_name;

  std::cerr << "[Stage4] CURRENT -> " << manifest_name << "\n";

  leveldb::SequentialFile* file = nullptr;
  CheckOK(env->NewSequentialFile(manifest_path, &file),
          "NewSequentialFile(MANIFEST)");

  ManifestReporter reporter;
  leveldb::log::Reader reader(file, &reporter, true /*checksum*/, 0);

  leveldb::Slice record;
  std::string scratch;

  bool found = false;
  std::vector<uint32_t> replicas;

  while (reader.ReadRecord(&record, &scratch)) {
    leveldb::VersionEdit edit;
    leveldb::Status ds = edit.DecodeFrom(record);
    if (!ds.ok()) continue;

    replicas.clear();
    if (edit.GetFileReplicas(target_file, &replicas)) {
      found = true;
      break;
    }
  }

  delete file;
  file = nullptr;

  if (!found) {
    std::cerr << "[Stage4][WARN] MANIFEST does NOT contain replicas for file #"
              << target_file << " (maybe old DB format?)\n";
    return;
  }

  std::cerr << "[Stage4] MANIFEST replicas for file #" << target_file << ": [";
  for (size_t i = 0; i < replicas.size(); ++i) {
    if (i) std::cerr << ",";
    std::cerr << replicas[i];
  }
  std::cerr << "]\n";
}

}  // namespace

int main(int argc, char** argv) {
  leveldb::Env* env = leveldb::Env::Default();

  std::string base;
  CheckOK(env->GetTestDirectory(&base), "GetTestDirectory");

  const uint64_t ts = env->NowMicros();
  const std::string root = base + "/leveldb_md_stage4_" + std::to_string(ts);
  const std::string meta = root + "/meta";
  const std::string d0 = root + "/d0";
  const std::string d1 = root + "/d1";

  CheckOK(env->CreateDir(root), "CreateDir(root)");

  std::cerr << "[Stage4] root=" << root << "\n";
  std::cerr << "[Stage4] meta=" << meta << "\n";
  std::cerr << "[Stage4] data_dirs=[" << d0 << ", " << d1 << "]\n";

  leveldb::Options options;
  options.create_if_missing = true;
  options.enable_multi_disk = true;
  options.data_dirs = {d0, d1};
  options.replication_factor = 2;

  options.write_buffer_size = 64 * 1024;  // 64KB
  options.compression = leveldb::kNoCompression;

  leveldb::DB* db = nullptr;
  CheckOK(leveldb::DB::Open(options, meta, &db), "DB::Open(meta)");

  if (!env->FileExists(d0) || !env->FileExists(d1)) {
    std::cerr << "[FAIL] data_dirs not created by DB::Open\n";
    return 2;
  }
  std::cerr << "[Stage4] data_dirs created OK\n";

  // 写入一些 key
  leveldb::WriteOptions wo;
  wo.sync = false;
  const std::string value(1024, 'v');
  const int kN = 500;

  std::cerr << "[Stage4] Writing " << kN << " keys...\n";
  for (int i = 0; i < kN; ++i) {
    std::string key = "k" + std::to_string(i);
    CheckOK(db->Put(wo, key, value), "Put");
  }

  std::cerr << "[Stage4] Forcing CompactRange...\n";
  db->CompactRange(nullptr, nullptr);

  delete db;
  db = nullptr;

  // 观察目录分布（Stage3 行为）
  std::vector<std::string> sst0, sst1;
  const int c0 = ListSST(env, d0, &sst0);
  const int c1 = ListSST(env, d1, &sst1);

  PrintDir(env, meta, "[Stage4] meta dir");
  PrintDir(env, d0, "[Stage4] d0 dir");
  PrintDir(env, d1, "[Stage4] d1 dir");

  if (c0 <= 0 || c1 <= 0) {
    std::cerr << "[FAIL] expected SSTs in BOTH data dirs. got: d0=" << c0
              << " d1=" << c1 << "\n";
    return 3;
  }
  if (!HasIntersection(sst0, sst1)) {
    std::cerr << "[FAIL] replication_factor=2 but d0/d1 have no common SST names.\n";
    return 4;
  }

  // 从目录里选一个 SST 文件名，解析出 file number，然后去 MANIFEST 验证
  const uint64_t file_no = ParseFileNumber(sst0[0]);
  if (file_no == 0) {
    std::cerr << "[Stage4][WARN] cannot parse file number from " << sst0[0]
              << "\n";
  } else {
    DumpReplicaFromManifest(env, meta, file_no);
  }

  // 重新打开，读回数据
  std::cerr << "[Stage4] Reopening DB...\n";
  CheckOK(leveldb::DB::Open(options, meta, &db), "DB::Open(meta) reopen");

  leveldb::ReadOptions ro;
  std::string got;
  for (int i = 0; i < 10; ++i) {
    std::string key = "k" + std::to_string(i * 37);
    got.clear();
    CheckOK(db->Get(ro, key, &got), "Get");
    if (got != value) {
      std::cerr << "[FAIL] value mismatch for key=" << key
                << " got_size=" << got.size() << "\n";
      return 5;
    }
  }

  delete db;
  db = nullptr;

  std::cerr << "[PASS] Multi-disk Stage4 smoke OK.\n";
  return 0;
}
