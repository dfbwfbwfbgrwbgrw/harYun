import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

/**
 * 115「电脑端」下载接口（proapi.115.com/app/chrome/downurl）请求/响应加解密。
 * （移植自 Kotlin Pan115Crypto，参考 115 官方客户端协议。）
 *
 * 网页端接口对大文件直接拒发直链（50028/50029），电脑端走 proapi +
 * RSA/XOR 包装的私有协议。协议结构：
 * - 请求：data = base64( RSA( 16字节key || 密文 ) )，RSA 为 1024 位、指数 65537、128 字节分块；
 * - 响应：base64( RSA密文 ) → 去掉前 16 字节（服务端 salt）后按 12/4 两段 XOR 解出明文 JSON。
 * 客户端侧的「RSA」只是 modPow(e)（服务端拿私钥做的本质是签名），公钥即可解回。
 */

/** XOR 密钥表（144 字节，与参考实现逐字节一致，改动前先核对） */
const KEY_TABLE: number[] = [
  0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a,
  0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
  0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4,
  0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
  0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86,
  0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
  0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd,
  0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
  0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e,
  0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
  0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34,
  0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
  0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59,
  0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
  0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77,
  0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
  0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b,
  0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5
];

/** 12 字节长密钥 */
const LONG_KEY: number[] = [
  0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46
];

/** 1024 位 RSA 公钥模数（115 电脑端内置公钥） */
const MODULUS_HEX: string =
  '8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021' +
  '36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633' +
  '8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1' +
  '0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683';

const RSA_ENCODE_BLOCK: number = 117;  // 128 - 11
const RSA_BLOCK: number = 128;

function bigModulus(): bigint {
  return BigInt(`0x${MODULUS_HEX}`);
}

const EXPONENT: bigint = BigInt(0x10001);

/** 快速幂：base^exp mod mod（exp 为 65537，仅 17 轮平方） */
function modPow(base: bigint, exp: bigint, mod: bigint): bigint {
  let result: bigint = BigInt(1);
  let b: bigint = base % mod;
  let e: bigint = exp;
  while (e > BigInt(0)) {
    if ((e & BigInt(1)) === BigInt(1)) {
      result = (result * b) % mod;
    }
    b = (b * b) % mod;
    e = e >> BigInt(1);
  }
  return result;
}

/** 大端字节 → 非负 BigInt */
function bytesToBigInt(bytes: Uint8Array): bigint {
  let result: bigint = BigInt(0);
  for (let i: number = 0; i < bytes.length; i++) {
    result = (result << BigInt(8)) | BigInt(bytes[i]);
  }
  return result;
}

/** BigInt → 固定 length 字节大端表示（左补 0） */
function bigIntToFixedBytes(value: bigint, length: number): Uint8Array {
  const out: Uint8Array = new Uint8Array(length);
  let v: bigint = value;
  for (let i: number = length - 1; i >= 0; i--) {
    out[i] = Number(v & BigInt(0xff));
    v = v >> BigInt(8);
  }
  return out;
}

/** 参考实现 deriveKey：out[i] = ((seed[i] + KEY_TABLE[size*i]) & 0xff) ^ KEY_TABLE[size*(size-1-i)] */
function deriveKey(seed: Uint8Array, size: number): Uint8Array {
  const out: Uint8Array = new Uint8Array(size);
  for (let i: number = 0; i < size; i++) {
    const left: number = KEY_TABLE[size * i];
    const right: number = KEY_TABLE[size * (size - 1 - i)];
    out[i] = ((((seed[i % seed.length]) + left) & 0xff) ^ right) & 0xff;
  }
  return out;
}

/** 参考实现 xorTransform：先处理 len%4 前缀，其余整体平移 */
function xorTransform(data: Uint8Array, key: Uint8Array): void {
  const offset: number = data.length % 4;
  for (let i: number = 0; i < offset; i++) {
    data[i] = (data[i] ^ key[i % key.length]) & 0xff;
  }
  for (let i: number = offset; i < data.length; i++) {
    data[i] = (data[i] ^ key[(i - offset) % key.length]) & 0xff;
  }
}

function reverseBytes(data: Uint8Array): void {
  let l: number = 0;
  let r: number = data.length - 1;
  while (l < r) {
    const tmp: number = data[l];
    data[l] = data[r];
    data[r] = tmp;
    l++;
    r--;
  }
}

/** XOR → 反转 → 长密钥再 XOR */
function symmetricEncode(data: Uint8Array, key: Uint8Array): void {
  xorTransform(data, deriveKey(key, 4));
  reverseBytes(data);
  xorTransform(data, new Uint8Array(LONG_KEY));
}

/** 服务端 salt 反 XOR → 反转 → 我们的 key 再 XOR */
function symmetricDecode(data: Uint8Array, key: Uint8Array, salt: Uint8Array): void {
  xorTransform(data, deriveKey(salt, 12));
  reverseBytes(data);
  xorTransform(data, deriveKey(key, 4));
}

/** RSA 分块「加密」：PKCS#1 v1.5 type2 填充后按公钥指数 modPow */
function rsaEncrypt(input: Uint8Array): Uint8Array {
  const parts: Uint8Array[] = [];
  let offset: number = 0;
  while (offset < input.length) {
    const size: number = Math.min(RSA_ENCODE_BLOCK, input.length - offset);
    const block: Uint8Array = new Uint8Array(RSA_BLOCK).fill(0xff);
    block[0] = 0;
    block[1] = 2;
    const separator: number = RSA_BLOCK - size - 1;
    block[separator] = 0;
    for (let i: number = 0; i < size; i++) {
      block[separator + 1 + i] = input[offset + i];
    }
    parts.push(bigIntToFixedBytes(modPow(bytesToBigInt(block), EXPONENT, bigModulus()), RSA_BLOCK));
    offset += size;
  }
  let total: number = 0;
  for (const p of parts) {
    total += p.length;
  }
  const out: Uint8Array = new Uint8Array(total);
  let pos: number = 0;
  for (const p of parts) {
    for (let i: number = 0; i < p.length; i++) {
      out[pos + i] = p[i];
    }
    pos += p.length;
  }
  return out;
}

/** RSA 分块「解密」：公钥指数还原后剥离 PKCS#1 v1.5 填充 */
function rsaDecrypt(input: Uint8Array): Uint8Array {
  const parts: Uint8Array[] = [];
  let offset: number = 0;
  while (offset < input.length) {
    const size: number = Math.min(RSA_BLOCK, input.length - offset);
    const block: Uint8Array = new Uint8Array(size);
    for (let i: number = 0; i < size; i++) {
      block[i] = input[offset + i];
    }
    const plain: Uint8Array = bigIntToFixedBytes(modPow(bytesToBigInt(block), EXPONENT, bigModulus()), RSA_BLOCK);
    // PKCS#1 v1.5：0x00 0x02 <填充> 0x00 <数据>，从第 2 字节起找第一个 0x00
    let start: number = -1;
    for (let i: number = 2; i < plain.length; i++) {
      if (plain[i] === 0) {
        start = i + 1;
        break;
      }
    }
    if (start < 1 || start >= plain.length) {
      throw new Error('115 响应缺少 RSA 分隔符');
    }
    const data: Uint8Array = new Uint8Array(plain.length - start);
    for (let i: number = 0; i < data.length; i++) {
      data[i] = plain[start + i];
    }
    parts.push(data);
    offset += size;
  }
  let total: number = 0;
  for (const p of parts) {
    total += p.length;
  }
  const out: Uint8Array = new Uint8Array(total);
  let pos: number = 0;
  for (const p of parts) {
    for (let i: number = 0; i < p.length; i++) {
      out[pos + i] = p[i];
    }
    pos += p.length;
  }
  return out;
}

export class Pan115Crypto {
  /** 生成一次请求用的 16 字节 key（响应用同一个 key 解） */
  static newKey(): Uint8Array {
    const rand: cryptoFramework.Random = cryptoFramework.createRandom();
    return rand.generateRandomSync(16).data;
  }

  /** 明文 payload → 请求体 data 参数值（base64） */
  static encode(payload: string, key: Uint8Array): string {
    if (key.length !== 16) {
      throw new Error('115 协议 key 必须为 16 字节');
    }
    const encoder: util.TextEncoder = new util.TextEncoder();
    const body: Uint8Array = encoder.encodeInto(payload);
    symmetricEncode(body, key);
    const plain: Uint8Array = new Uint8Array(16 + body.length);
    for (let i: number = 0; i < 16; i++) {
      plain[i] = key[i];
    }
    for (let i: number = 0; i < body.length; i++) {
      plain[16 + i] = body[i];
    }
    const b64: util.Base64Helper = new util.Base64Helper();
    return b64.encodeToStringSync(rsaEncrypt(plain)).replace(/\r?\n/g, '');
  }

  /** 响应 data 字段（base64）→ 明文 JSON */
  static decode(data: string, key: Uint8Array): string {
    if (key.length !== 16) {
      throw new Error('115 协议 key 必须为 16 字节');
    }
    const b64: util.Base64Helper = new util.Base64Helper();
    const decrypted: Uint8Array = rsaDecrypt(b64.decodeSync(data));
    if (decrypted.length <= 16) {
      throw new Error('115 响应长度异常');
    }
    const salt: Uint8Array = new Uint8Array(16);
    for (let i: number = 0; i < 16; i++) {
      salt[i] = decrypted[i];
    }
    const body: Uint8Array = new Uint8Array(decrypted.length - 16);
    for (let i: number = 0; i < body.length; i++) {
      body[i] = decrypted[16 + i];
    }
    symmetricDecode(body, key, salt);
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
    return decoder.decodeWithStream(body);
  }
}
