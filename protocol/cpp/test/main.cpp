// main.cpp - Host-side unit tests for the CoopControl Stage 1A protocol.
//
// Usage: coop_protocol_tests [path-to-golden_vectors.json]
// Default vector path: protocol/test-vectors/golden_vectors.json (run from
// the repository root). Exit code 0 on success, 1 on any failure.
//
// This test exercises only host code: serialization, CRC-32/ISO-HDLC,
// SHA-256, and strict canonical parsing. No ESP32, NVS, GPIO, or network.

#include <cstdint>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <string_view>

#include "../coop_protocol.hpp"

namespace {

int g_failures = 0;
int g_checks = 0;

#define CHECK(cond, msg)                                              \
    do {                                                              \
        ++g_checks;                                                   \
        if (!(cond)) {                                                \
            ++g_failures;                                             \
            std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, msg);  \
        }                                                             \
    } while (0)

#define CHECK_EQ_STR(actual, expected, msg)                           \
    do {                                                              \
        ++g_checks;                                                   \
        const std::string a_ = (actual);                              \
        const std::string e_ = (expected);                            \
        if (a_ != e_) {                                               \
            ++g_failures;                                             \
            std::printf("FAIL %s:%d: %s\n  actual:   %s\n  expected: %s\n", \
                        __FILE__, __LINE__, msg, a_.c_str(),         \
                        e_.c_str());                                  \
        }                                                             \
    } while (0)

// --- Minimal JSON reader for the flat golden_vectors.json -------------

std::string readFile(const std::string& path) {
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        std::fprintf(stderr, "cannot open %s\n", path.c_str());
        std::exit(2);
    }
    std::ostringstream ss;
    ss << in.rdbuf();
    return ss.str();
}

size_t findKey(const std::string& json, const std::string& key) {
    const std::string needle = "\"" + key + "\"";
    const size_t p = json.find(needle);
    if (p == std::string::npos) {
        std::fprintf(stderr, "missing key %s in golden vectors\n", key.c_str());
        std::exit(2);
    }
    size_t colon = json.find(':', p + needle.size());
    if (colon == std::string::npos) std::exit(2);
    return colon + 1;
}

// Decode a JSON string starting at the opening quote at `pos`.
std::string jsonString(const std::string& json, size_t pos) {
    while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t' ||
                                 json[pos] == '\n' || json[pos] == '\r'))
        ++pos;
    if (pos >= json.size() || json[pos] != '"') {
        std::fprintf(stderr, "expected string for key\n");
        std::exit(2);
    }
    ++pos;
    std::string out;
    while (pos < json.size()) {
        const char c = json[pos++];
        if (c == '"') return out;
        if (c == '\\') {
            if (pos >= json.size()) break;
            const char e = json[pos++];
            switch (e) {
                case 'n': out += '\n'; break;
                case 'r': out += '\r'; break;
                case 't': out += '\t'; break;
                case 'b': out += '\b'; break;
                case 'f': out += '\f'; break;
                case '/': out += '/'; break;
                case '\\': out += '\\'; break;
                case '"': out += '"'; break;
                case 'u': {
                    // Only BMP chars below 0x80 appear in our vectors.
                    if (pos + 4 > json.size()) std::exit(2);
                    unsigned cp = 0;
                    for (int i = 0; i < 4; i++) {
                        const char h = json[pos++];
                        cp <<= 4;
                        if (h >= '0' && h <= '9') cp += h - '0';
                        else if (h >= 'a' && h <= 'f') cp += h - 'a' + 10;
                        else if (h >= 'A' && h <= 'F') cp += h - 'A' + 10;
                        else std::exit(2);
                    }
                    if (cp < 0x80) out += char(cp);
                    else { out += '?'; }  // not needed by these vectors
                    break;
                }
                default: std::exit(2);
            }
        } else {
            out += c;
        }
    }
    std::fprintf(stderr, "unterminated JSON string\n");
    std::exit(2);
}

uint64_t jsonUint(const std::string& json, const std::string& key) {
    size_t pos = findKey(json, key);
    while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t' ||
                                 json[pos] == '\n' || json[pos] == '\r'))
        ++pos;
    uint64_t v = 0;
    bool any = false;
    while (pos < json.size() && json[pos] >= '0' && json[pos] <= '9') {
        v = v * 10 + uint64_t(json[pos++] - '0');
        any = true;
    }
    if (!any) {
        std::fprintf(stderr, "bad uint for key %s\n", key.c_str());
        std::exit(2);
    }
    return v;
}

struct Golden {
    std::string device_id, command_id, body, body_sha256, key_id;
    uint64_t grant_serial, sequence, request_timestamp;
    std::string method, path;
    std::string ccreq1_preimage, request_fingerprint;
    std::string ack_result;
    uint64_t result_at, ack_timestamp;
    std::string ccack1_preimage, ccack1_digest;
    std::string sha256_abc, sha256_empty, sha256_mb_in, sha256_mb;
    std::string crc32_kat;
};

Golden loadGolden(const std::string& path) {
    const std::string j = readFile(path);
    Golden g;
    g.device_id = jsonString(j, findKey(j, "device_id"));
    g.command_id = jsonString(j, findKey(j, "command_id"));
    g.body = jsonString(j, findKey(j, "body"));
    g.body_sha256 = jsonString(j, findKey(j, "body_sha256"));
    g.key_id = jsonString(j, findKey(j, "key_id"));
    g.grant_serial = jsonUint(j, "grant_serial");
    g.sequence = jsonUint(j, "sequence");
    g.request_timestamp = jsonUint(j, "request_timestamp");
    g.method = jsonString(j, findKey(j, "method"));
    g.path = jsonString(j, findKey(j, "path"));
    g.ccreq1_preimage = jsonString(j, findKey(j, "ccreq1_preimage"));
    g.request_fingerprint = jsonString(j, findKey(j, "request_fingerprint"));
    g.ack_result = jsonString(j, findKey(j, "ack_result"));
    g.result_at = jsonUint(j, "result_at");
    g.ack_timestamp = jsonUint(j, "ack_timestamp");
    g.ccack1_preimage = jsonString(j, findKey(j, "ccack1_preimage"));
    g.ccack1_digest = jsonString(j, findKey(j, "ccack1_digest"));
    g.sha256_abc = jsonString(j, findKey(j, "sha256_abc"));
    g.sha256_empty = jsonString(j, findKey(j, "sha256_empty"));
    g.sha256_mb_in = jsonString(j, findKey(j, "sha256_multiblock_input"));
    g.sha256_mb = jsonString(j, findKey(j, "sha256_multiblock"));
    g.crc32_kat = jsonString(j, findKey(j, "crc32_123456789"));
    return g;
}

coopproto::Ccreq1Fields goldenRequest(const Golden& g) {
    coopproto::Ccreq1Fields f;
    f.device_id = g.device_id;
    f.key_id = g.key_id;
    f.grant_serial = g.grant_serial;
    f.sequence = uint32_t(g.sequence);
    f.timestamp = g.request_timestamp;
    f.method = g.method;
    f.path = g.path;
    f.body_sha256 = g.body_sha256;
    return f;
}

coopproto::Ccack1Fields goldenAck(const Golden& g) {
    coopproto::Ccack1Fields f;
    f.device_id = g.device_id;
    f.key_id = g.key_id;
    f.grant_serial = g.grant_serial;
    f.command_id = g.command_id;
    f.request_fingerprint = g.request_fingerprint;
    f.result = g.ack_result;
    f.result_at = g.result_at;
    f.timestamp = g.ack_timestamp;
    return f;
}

std::string crlf(std::string s) {
    std::string out;
    out.reserve(s.size() + 16);
    for (char c : s) {
        if (c == '\n') out += "\r\n";
        else out += c;
    }
    return out;
}

void testHashKat(const Golden& g) {
    CHECK_EQ_STR(coopproto::sha256Hex("abc"), g.sha256_abc, "SHA-256(\"abc\") KAT");
    CHECK_EQ_STR(coopproto::sha256Hex(""), g.sha256_empty, "SHA-256(\"\") KAT");
    CHECK_EQ_STR(coopproto::sha256Hex(g.sha256_mb_in), g.sha256_mb,
                 "SHA-256 multi-block KAT");
    CHECK(coopproto::crc32IsoHdlc("123456789") == 0xCBF43926u,
          "CRC-32/ISO-HDLC KAT");
    CHECK_EQ_STR(coopproto::crc32IsoHdlcHex("123456789"), g.crc32_kat,
                 "CRC-32/ISO-HDLC hex KAT");
}

void testGoldenVectors(const Golden& g) {
    // Body digest over the exact canonical JSON bytes.
    CHECK_EQ_STR(coopproto::bodySha256Hex(g.body), g.body_sha256,
                 "body SHA-256 golden");

    // Body hashing is over exact bytes: whitespace or key-order changes
    // must change the digest. This helper does not canonicalize JSON.
    CHECK(coopproto::sha256Hex("{\"a\":1,\"b\":2}") !=
              coopproto::sha256Hex("{\"b\":2,\"a\":1}"),
          "key order changes body hash");
    CHECK(coopproto::sha256Hex("{\"a\":1}") !=
              coopproto::sha256Hex("{ \"a\":1 }"),
          "whitespace changes body hash");

    // CCREQ1 preimage bytes and request fingerprint.
    const std::string req = coopproto::buildCcreq1(goldenRequest(g));
    CHECK_EQ_STR(req, g.ccreq1_preimage, "CCREQ1 preimage golden");
    CHECK(!req.empty() && req.back() != '\n', "CCREQ1 has no trailing newline");
    CHECK(req.find("\r") == std::string::npos, "CCREQ1 has no CR");
    CHECK_EQ_STR(coopproto::requestFingerprint(req), g.request_fingerprint,
                 "CCREQ1 request fingerprint golden");

    // CCACK1 preimage bytes and digest.
    const std::string ack = coopproto::buildCcack1(goldenAck(g));
    CHECK_EQ_STR(ack, g.ccack1_preimage, "CCACK1 preimage golden");
    CHECK(!ack.empty() && ack.back() != '\n', "CCACK1 has no trailing newline");
    CHECK(ack.find("\r") == std::string::npos, "CCACK1 has no CR");
    CHECK_EQ_STR(coopproto::ackDigest(ack), g.ccack1_digest,
                 "CCACK1 digest golden");
}

void testRoundTrip(const Golden& g) {
    const auto req = coopproto::parseCcreq1(g.ccreq1_preimage);
    CHECK(req.has_value(), "parseCcreq1 accepts golden preimage");
    if (req) {
        CHECK_EQ_STR(req->device_id, g.device_id, "parse device_id");
        CHECK_EQ_STR(req->key_id, g.key_id, "parse key_id");
        CHECK(req->grant_serial == g.grant_serial, "parse grant_serial");
        CHECK(req->sequence == g.sequence, "parse sequence");
        CHECK(req->timestamp == g.request_timestamp, "parse timestamp");
        CHECK_EQ_STR(req->method, g.method, "parse method");
        CHECK_EQ_STR(req->path, g.path, "parse path");
        CHECK_EQ_STR(req->body_sha256, g.body_sha256, "parse body_sha256");
        CHECK_EQ_STR(coopproto::buildCcreq1(*req), g.ccreq1_preimage,
                     "CCREQ1 build(parse(x)) == x");
    }

    const auto ack = coopproto::parseCcack1(g.ccack1_preimage);
    CHECK(ack.has_value(), "parseCcack1 accepts golden preimage");
    if (ack) {
        CHECK_EQ_STR(ack->command_id, g.command_id, "parse command_id");
        CHECK_EQ_STR(ack->request_fingerprint, g.request_fingerprint,
                     "parse request_fingerprint");
        CHECK_EQ_STR(ack->result, g.ack_result, "parse result");
        CHECK(ack->result_at == g.result_at, "parse result_at");
        CHECK(ack->timestamp == g.ack_timestamp, "parse timestamp");
        CHECK_EQ_STR(coopproto::buildCcack1(*ack), g.ccack1_preimage,
                     "CCACK1 build(parse(x)) == x");
    }
}

void testMalformedCcreq1(const Golden& g) {
    const std::string good = g.ccreq1_preimage;

    CHECK(!coopproto::parseCcreq1(crlf(good)).has_value(), "reject CRLF");
    CHECK(!coopproto::parseCcreq1(good + "\n").has_value(), "reject trailing LF");
    CHECK(!coopproto::parseCcreq1(good + "\r\n").has_value(), "reject trailing CRLF");
    CHECK(!coopproto::parseCcreq1("COOPCMD/1\n" + good.substr(7)).has_value(),
          "reject wrong magic");
    CHECK(!coopproto::parseCcreq1(good.substr(0, good.size() - 1)).has_value(),
          "reject truncated body_sha256");

    // Uppercase hex in key_id.
    {
        std::string bad = good;
        const size_t p = bad.find("key_id=") + 7;
        bad[p] = 'A';
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject uppercase key_id hex");
    }
    // Uppercase hex in body_sha256.
    {
        std::string bad = good;
        const size_t p = bad.rfind("body_sha256=") + 12;
        bad[p] = 'B';
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject uppercase body_sha256 hex");
    }
    // Wrong digest length (63 hex chars).
    {
        std::string bad = good;
        const size_t p = bad.rfind("body_sha256=") + 12;
        bad.erase(p + 63, 1);
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject 63-char digest");
    }
    // Non-hex digest character.
    {
        std::string bad = good;
        const size_t p = bad.rfind("body_sha256=") + 12;
        bad[p] = 'g';
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject non-hex digest");
    }
    // Invalid UUID: uppercase.
    {
        std::string bad = good;
        const size_t p = bad.find("device_id=") + 10;
        bad[p] = 'A';
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject uppercase device_id");
    }
    // Invalid UUID: bad version nibble.
    {
        std::string bad = good;
        const size_t p = bad.find("device_id=") + 10 + 14;
        bad[p] = '0';
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject bad UUID version");
    }
    // Invalid UUID: missing hyphen.
    {
        std::string bad = good;
        const size_t p = bad.find("device_id=") + 10 + 8;
        bad[p] = '0';
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject UUID without hyphen");
    }
    // Invalid decimal: leading zero in sequence.
    {
        std::string bad = good;
        const size_t p = bad.find("sequence=") + 9;
        bad.insert(p, "0");
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject leading-zero sequence");
    }
    // Invalid decimal: plus sign.
    {
        std::string bad = good;
        const size_t p = bad.find("timestamp=") + 10;
        bad.insert(p, "+");
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject +timestamp");
    }
    // Reserved sequence 0xFFFFFFFF.
    {
        std::string bad = good;
        const size_t p = bad.find("sequence=") + 9;
        const size_t e = bad.find('\n', p);
        bad.replace(p, e - p, "4294967295");
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject reserved sequence");
    }
    // Wrong field order.
    {
        std::string bad = good;
        const size_t a = bad.find("sequence=");
        const size_t b = bad.find("timestamp=");
        // swap the two whole lines
        const size_t aEnd = bad.find('\n', a);
        const size_t bEnd = bad.find('\n', b);
        std::string lineA = bad.substr(a, aEnd - a);
        std::string lineB = bad.substr(b, bEnd - b);
        bad.replace(a, bEnd - a, lineB + "\n" + lineA);
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject reordered fields");
    }
    // Missing field (drop grant_serial line).
    {
        std::string bad = good;
        const size_t p = bad.find("grant_serial=");
        const size_t e = bad.find('\n', p);
        bad.erase(p, e - p + 1);
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject missing field");
    }
    // Lowercase method.
    {
        std::string bad = good;
        const size_t p = bad.find("method=") + 7;
        bad[p] = 'p';  // "pOST"
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject lowercase method");
    }
    // Path without leading slash.
    {
        std::string bad = good;
        const size_t p = bad.rfind("path=") + 5;
        bad[p] = 'v';
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject path w/o slash");
    }
    // Path with space.
    {
        std::string bad = good;
        bad.insert(bad.rfind("body_sha256="), " ");
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject path with space");
    }
    // Path with query string.
    {
        std::string bad = good;
        const size_t p = bad.rfind("path=") + 5;
        const size_t e = bad.find('\n', p);
        bad.replace(p, e - p, "/v1/commands?x=1");
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject path with query");
    }
    // Path with fragment.
    {
        std::string bad = good;
        const size_t p = bad.rfind("path=") + 5;
        const size_t e = bad.find('\n', p);
        bad.replace(p, e - p, "/v1/commands#frag");
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "reject path with fragment");
    }
    // Zero-valued positive-required fields.
    for (const char* field : {"grant_serial", "sequence", "timestamp"}) {
        std::string bad = good;
        const size_t p = bad.find(std::string(field) + "=");
        const size_t eol = bad.find('\n', p);
        bad.replace(p + std::string(field).size() + 1, eol - p - std::string(field).size() - 1, "0");
        CHECK(!coopproto::parseCcreq1(bad).has_value(),
              (std::string("reject zero ") + field).c_str());
    }
}

void testMalformedCcack1(const Golden& g) {
    const std::string good = g.ccack1_preimage;

    CHECK(!coopproto::parseCcack1(crlf(good)).has_value(), "ack: reject CRLF");
    CHECK(!coopproto::parseCcack1(good + "\n").has_value(), "ack: reject trailing LF");
    CHECK(!coopproto::parseCcack1("CCREQ1\n" + good.substr(7)).has_value(),
          "ack: reject wrong magic");
    {
        std::string bad = good;
        const size_t p = bad.find("request_fingerprint=") + 20;
        bad[p] = 'C';  // uppercase hex
        CHECK(!coopproto::parseCcack1(bad).has_value(), "ack: reject uppercase fingerprint");
    }
    {
        std::string bad = good;
        const size_t p = bad.find("result_at=") + 10;
        bad.insert(p, "0");  // leading zero
        CHECK(!coopproto::parseCcack1(bad).has_value(), "ack: reject leading-zero result_at");
    }
    {
        std::string bad = good;
        const size_t p = bad.find("command_id=") + 11 + 14;
        bad[p] = '9';  // bad version nibble
        CHECK(!coopproto::parseCcack1(bad).has_value(), "ack: reject bad command_id version");
    }
    {
        std::string bad = good;
        const size_t p = bad.find("result=") + 7;
        bad[p] = 'A';  // uppercase result token
        CHECK(!coopproto::parseCcack1(bad).has_value(), "ack: reject uppercase result");
    }
    {
        std::string bad = good;
        const size_t p = bad.find("timestamp=") + 10;
        bad.insert(p, " ");  // embedded space
        CHECK(!coopproto::parseCcack1(bad).has_value(), "ack: reject space in timestamp");
    }
    // Result must be one of the four terminal values.
    for (const char* badResult : {"ok", "9lives", "done", "success", "failed"}) {
        std::string bad = good;
        const size_t p = bad.find("result=") + 7;
        const size_t e = bad.find('\n', p);
        bad.replace(p, e - p, badResult);
        CHECK(!coopproto::parseCcack1(bad).has_value(),
              (std::string("ack: reject result '") + badResult + "'").c_str());
    }
    // All four terminal results are accepted.
    for (const char* okResult : {"accepted", "rejected", "not_executed", "uncertain"}) {
        std::string ok = good;
        const size_t p = ok.find("result=") + 7;
        const size_t e = ok.find('\n', p);
        ok.replace(p, e - p, okResult);
        CHECK(coopproto::parseCcack1(ok).has_value(),
              (std::string("ack: accept result '") + okResult + "'").c_str());
    }
}

void testSensitivity(const Golden& g) {
    const coopproto::Ccreq1Fields base = goldenRequest(g);
    const std::string basePre = coopproto::buildCcreq1(base);
    const std::string baseFp = coopproto::requestFingerprint(basePre);

    auto checkChange = [&](coopproto::Ccreq1Fields f, const char* what) {
        const std::string pre = coopproto::buildCcreq1(f);
        CHECK(pre != basePre, what);
        CHECK(coopproto::requestFingerprint(pre) != baseFp, what);
    };

    { auto f = base; f.device_id[0] = '0'; checkChange(f, "device_id change"); }
    { auto f = base; f.key_id[0] = '0'; checkChange(f, "key_id change"); }
    { auto f = base; f.grant_serial += 1; checkChange(f, "grant_serial change"); }
    { auto f = base; f.sequence += 1; checkChange(f, "sequence change"); }
    { auto f = base; f.timestamp += 1; checkChange(f, "timestamp change"); }
    { auto f = base; f.method = "GET"; checkChange(f, "method change"); }
    { auto f = base; f.path += "/x"; checkChange(f, "path change"); }
    { auto f = base; f.body_sha256[0] = '0'; checkChange(f, "body_sha256 change"); }

    const coopproto::Ccack1Fields abase = goldenAck(g);
    const std::string aPre = coopproto::buildCcack1(abase);
    const std::string aDig = coopproto::ackDigest(aPre);
    auto checkAckChange = [&](coopproto::Ccack1Fields f, const char* what) {
        const std::string pre = coopproto::buildCcack1(f);
        CHECK(pre != aPre, what);
        CHECK(coopproto::ackDigest(pre) != aDig, what);
    };
    { auto f = abase; f.command_id[0] = '0'; checkAckChange(f, "ack command_id change"); }
    { auto f = abase; f.request_fingerprint[0] = '0'; checkAckChange(f, "ack fingerprint change"); }
    { auto f = abase; f.result = "rejected"; checkAckChange(f, "ack result change"); }
    { auto f = abase; f.result_at += 1; checkAckChange(f, "ack result_at change"); }
    { auto f = abase; f.timestamp += 1; checkAckChange(f, "ack timestamp change"); }
    { auto f = abase; f.grant_serial += 1; checkAckChange(f, "ack grant_serial change"); }
}

void testDeterminism(const Golden& g) {
    const std::string a = coopproto::buildCcreq1(goldenRequest(g));
    const std::string b = coopproto::buildCcreq1(goldenRequest(g));
    CHECK_EQ_STR(a, b, "CCREQ1 deterministic");
    const std::string c = coopproto::buildCcack1(goldenAck(g));
    const std::string d = coopproto::buildCcack1(goldenAck(g));
    CHECK_EQ_STR(c, d, "CCACK1 deterministic");

    // Builder rejects invalid fields.
    bool threw = false;
    try {
        auto f = goldenRequest(g);
        f.sequence = 0xFFFFFFFFu;
        coopproto::buildCcreq1(f);
    } catch (const std::invalid_argument&) { threw = true; }
    CHECK(threw, "buildCcreq1 rejects reserved sequence");

    threw = false;
    try {
        auto f = goldenAck(g);
        f.request_fingerprint = "zz";
        coopproto::buildCcack1(f);
    } catch (const std::invalid_argument&) { threw = true; }
    CHECK(threw, "buildCcack1 rejects bad fingerprint");
}

void testUint64Boundaries(const Golden& g) {
    const uint64_t kInt64MaxPlus1 = 0x8000000000000000ull;
    const uint64_t kUint64Max = 0xFFFFFFFFFFFFFFFFull;

    // --- CCREQ1: positive-required uint64 fields -------------------------
    {
        auto f = goldenRequest(g);
        f.grant_serial = kUint64Max;
        f.timestamp = kInt64MaxPlus1;
        const std::string pre = coopproto::buildCcreq1(f);
        CHECK(pre.find("grant_serial=18446744073709551615") != std::string::npos,
              "CCREQ1 serializes UINT64_MAX grant_serial");
        CHECK(pre.find("timestamp=9223372036854775808") != std::string::npos,
              "CCREQ1 serializes INT64_MAX+1 timestamp");
        const auto parsed = coopproto::parseCcreq1(pre);
        CHECK(parsed.has_value(), "CCREQ1 parses UINT64 boundary values");
        if (parsed) {
            CHECK(parsed->grant_serial == kUint64Max, "grant_serial round-trip");
            CHECK(parsed->timestamp == kInt64MaxPlus1, "timestamp round-trip");
        }
    }
    // grant_serial = 0 rejected by builder and parser.
    {
        auto f = goldenRequest(g);
        f.grant_serial = 0;
        bool threw = false;
        try { coopproto::buildCcreq1(f); }
        catch (const std::invalid_argument&) { threw = true; }
        CHECK(threw, "buildCcreq1 rejects grant_serial=0");
        std::string bad = g.ccreq1_preimage;
        const size_t p = bad.find("grant_serial=") + 13;
        const size_t e = bad.find('\n', p);
        bad.replace(p, e - p, "0");
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "parse rejects grant_serial=0");
    }
    // sequence = 0 rejected.
    {
        auto f = goldenRequest(g);
        f.sequence = 0;
        bool threw = false;
        try { coopproto::buildCcreq1(f); }
        catch (const std::invalid_argument&) { threw = true; }
        CHECK(threw, "buildCcreq1 rejects sequence=0");
        std::string bad = g.ccreq1_preimage;
        const size_t p = bad.find("sequence=") + 9;
        const size_t e = bad.find('\n', p);
        bad.replace(p, e - p, "0");
        CHECK(!coopproto::parseCcreq1(bad).has_value(), "parse rejects sequence=0");
    }
    // timestamp = 0 rejected.
    {
        auto f = goldenRequest(g);
        f.timestamp = 0;
        bool threw = false;
        try { coopproto::buildCcreq1(f); }
        catch (const std::invalid_argument&) { threw = true; }
        CHECK(threw, "buildCcreq1 rejects timestamp=0");
    }
    // UINT64_MAX + 1 (20 digits, overflows) rejected by parser.
    {
        std::string bad = g.ccack1_preimage;
        const size_t p = bad.find("grant_serial=") + 13;
        const size_t e = bad.find('\n', p);
        bad.replace(p, e - p, "18446744073709551616");
        CHECK(!coopproto::parseCcack1(bad).has_value(),
              "parse rejects grant_serial > UINT64_MAX");
    }

    // --- CCACK1: full 0..UINT64_MAX range --------------------------------
    {
        auto f = goldenAck(g);
        f.result_at = 0;                    // untrusted-clock sentinel allowed
        f.timestamp = kUint64Max;
        f.grant_serial = kInt64MaxPlus1;
        const std::string pre = coopproto::buildCcack1(f);
        CHECK(pre.find("result_at=0") != std::string::npos,
              "CCACK1 serializes result_at=0");
        CHECK(pre.find("timestamp=18446744073709551615") != std::string::npos,
              "CCACK1 serializes UINT64_MAX timestamp");
        const auto parsed = coopproto::parseCcack1(pre);
        CHECK(parsed.has_value(), "CCACK1 parses uint64 boundary values");
        if (parsed) {
            CHECK(parsed->result_at == 0, "result_at=0 round-trip");
            CHECK(parsed->timestamp == kUint64Max, "timestamp round-trip");
            CHECK(parsed->grant_serial == kInt64MaxPlus1, "grant_serial round-trip");
        }
    }
    // INT64_MAX + 1 boundary explicitly.
    {
        auto f = goldenAck(g);
        f.result_at = kInt64MaxPlus1;
        const auto parsed = coopproto::parseCcack1(coopproto::buildCcack1(f));
        CHECK(parsed.has_value() && parsed->result_at == kInt64MaxPlus1,
              "CCACK1 INT64_MAX+1 result_at round-trip");
    }
    // CCACK1 grant_serial must be positive; result_at=0 and timestamp=0
    // remain valid sentinels.
    {
        auto f = goldenAck(g);
        f.grant_serial = 0;
        bool threw = false;
        try { coopproto::buildCcack1(f); }
        catch (const std::invalid_argument&) { threw = true; }
        CHECK(threw, "buildCcack1 rejects grant_serial=0");
        std::string bad = g.ccack1_preimage;
        const size_t p = bad.find("grant_serial=") + 13;
        const size_t e = bad.find('\n', p);
        bad.replace(p, e - p, "0");
        CHECK(!coopproto::parseCcack1(bad).has_value(),
              "parseCcack1 rejects grant_serial=0");
    }
    {
        auto f = goldenAck(g);
        f.result_at = 0;   // unknown result timestamp
        f.timestamp = 0;   // ack without trusted wall-clock time
        const auto parsed = coopproto::parseCcack1(coopproto::buildCcack1(f));
        CHECK(parsed.has_value(), "CCACK1 accepts result_at=0 timestamp=0");
        if (parsed) {
            CHECK(parsed->result_at == 0 && parsed->timestamp == 0,
                  "CCACK1 zero sentinels round-trip");
        }
    }
}

}  // namespace

int main(int argc, char** argv) {
    const std::string vecPath =
        (argc > 1) ? argv[1] : "protocol/test-vectors/golden_vectors.json";
    const Golden g = loadGolden(vecPath);

    testHashKat(g);
    testGoldenVectors(g);
    testRoundTrip(g);
    testMalformedCcreq1(g);
    testMalformedCcack1(g);
    testSensitivity(g);
    testDeterminism(g);
    testUint64Boundaries(g);

    std::printf("%d checks, %d failures\n", g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
