# frozen_string_literal: true

module JuggaloIcp
  # SHA-256 and HMAC-SHA256 in plain Ruby, for the `minimal` Build, which has
  # neither OpenSSL nor `digest`. Names no standard library and no Encoding
  # constant. Slow: JuggaloIcp.block_random uses the builder's
  # IC.hmac_sha256 where it exists, then OpenSSL::HMAC, and keeps the key's
  # states (hmac_states) between calls where it falls back to this.
  module SHA256
    K = [
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
      0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
      0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
      0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
      0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
      0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
      0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
      0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ].freeze
    H0 = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19].freeze
    MASK = 0xffffffff
    BLOCK = 64

    module_function

    # The 32-byte digest of a String's bytes.
    def digest(message) = finish(H0, message.b, 0).pack("N8")

    def hexdigest(message) = digest(message).unpack1("H*")

    # HMAC-SHA256 (RFC 2104) as 32 bytes.
    def hmac(key, message) = hmac_with(hmac_states(key), message)

    def hmac_hex(key, message) = hmac(key, message).unpack1("H*")

    # The key's part of HMAC, done once: the states after compressing the
    # padded key XOR ipad and XOR opad. Keep them while the key stays the
    # same; each HMAC then costs two compressions for a short message, not
    # seven (a key longer than a block is hashed first).
    def hmac_states(key)
      key = key.b
      key = digest(key) if key.bytesize > BLOCK
      key += "\x00".b * (BLOCK - key.bytesize)
      bytes = key.bytes
      [compress(H0, bytes.map { |k| k ^ 0x36 }.pack("C*")),
       compress(H0, bytes.map { |k| k ^ 0x5c }.pack("C*"))].freeze
    end

    # HMAC from hmac_states(key), as 32 bytes.
    def hmac_with(states, message)
      inner = finish(states[0], message.b, BLOCK).pack("N8")
      finish(states[1], inner, BLOCK).pack("N8")
    end

    # The state after compressing `bytes` and SHA-256's padding onto `state`,
    # `before` bytes having been compressed already.
    def finish(state, bytes, before)
      bits = (before + bytes.bytesize) * 8
      padded = bytes + "\x80".b + ("\x00".b * ((55 - bytes.bytesize) % 64)) + [bits >> 32, bits & MASK].pack("NN")
      (0...padded.bytesize).step(64) { |offset| state = compress(state, padded.byteslice(offset, 64)) }
      state
    end

    # One 64-byte block onto a state (8 words); returns the new state. The
    # rotations are written out: on a canister a method call per rotation
    # costs more than the arithmetic.
    def compress(state, block)
      w = block.unpack("N16")
      i = 16
      while i < 64
        x = w[i - 15]
        y = w[i - 2]
        s0 = (((x >> 7) | (x << 25)) ^ ((x >> 18) | (x << 14)) ^ (x >> 3)) & MASK
        s1 = (((y >> 17) | (y << 15)) ^ ((y >> 19) | (y << 13)) ^ (y >> 10)) & MASK
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & MASK
        i += 1
      end
      a, b, c, d, e, f, g, h = state
      i = 0
      while i < 64
        s1 = (((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7))) & MASK
        t1 = (h + s1 + ((e & f) ^ (~e & g)) + K[i] + w[i]) & MASK
        s0 = (((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10))) & MASK
        t2 = (s0 + ((a & b) ^ (a & c) ^ (b & c))) & MASK
        h = g
        g = f
        f = e
        e = (d + t1) & MASK
        d = c
        c = b
        b = a
        a = (t1 + t2) & MASK
        i += 1
      end
      [(state[0] + a) & MASK, (state[1] + b) & MASK, (state[2] + c) & MASK, (state[3] + d) & MASK,
       (state[4] + e) & MASK, (state[5] + f) & MASK, (state[6] + g) & MASK, (state[7] + h) & MASK]
    end
  end
end
