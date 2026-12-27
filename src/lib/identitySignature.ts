import crypto from 'crypto';

// XEdDSA: convert the X25519 identity key to Ed25519 and use node's verifier.
// https://signal.org/docs/specifications/xeddsa/
const P = (1n << 255n) - 19n;
const SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');
const mod = (value: bigint) => ((value % P) + P) % P;

function power(base: bigint, exponent: bigint): bigint {
  let result = 1n;
  let factor = mod(base);
  for (let e = exponent; e > 0n; e >>= 1n) {
    if (e & 1n) result = mod(result * factor);
    factor = mod(factor * factor);
  }
  return result;
}

const fromLittleEndian = (bytes: Buffer) => BigInt(`0x${Buffer.from(bytes).reverse().toString('hex')}`);

export function verifyIdentitySignature(identity: Buffer, message: Buffer, signature: Buffer): boolean {
  if (identity.length !== 33 || identity[0] !== 5 || signature.length !== 64) return false;
  const montgomery = Buffer.from(identity.subarray(1));
  montgomery[31] &= 0x7f;
  const u = fromLittleEndian(montgomery);
  if (u >= P - 1n) return false;
  const y = mod((u - 1n) * power(u + 1n, P - 2n));
  const edwards = Buffer.from(y.toString(16).padStart(64, '0'), 'hex').reverse();
  // sign bit lives in the top bit of the signature
  edwards[31] |= signature[63] & 0x80;
  const standard = Buffer.from(signature);
  standard[63] &= 0x7f;
  try {
    const key = crypto.createPublicKey({
      key: Buffer.concat([SPKI_PREFIX, edwards]), format: 'der', type: 'spki',
    });
    return crypto.verify(null, message, key, standard);
  } catch {
    return false;
  }
}
