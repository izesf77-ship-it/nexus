'use strict';
// Electron's BoringSSL-backed node:crypto does not expose every Node/OpenSSL
// cipher. Use the same RFC 8439 ChaCha20-Poly1305 construction on every desktop
// runtime through the pinned, audited noble-ciphers dependency. The wire is
// unchanged: 32-byte key, 12-byte nonce, AAD, ciphertext || 16-byte tag.
// Never fall back to another cipher or release unauthenticated plaintext.
const {chacha20poly1305}=require('@noble/ciphers/chacha');
function validate(key,nonce,aad,bytes,min){
 if(!Buffer.isBuffer(key)||key.length!==32||!Buffer.isBuffer(nonce)||nonce.length!==12||
    !Buffer.isBuffer(aad)||!Buffer.isBuffer(bytes)||bytes.length<min)throw new Error('Invalid ChaCha20-Poly1305 input');
}
// Share the fresh library allocation as a Buffer, so callers' zeroization
// also clears the original returned plaintext (rather than a second copy).
function ownedBuffer(v){return Buffer.from(v.buffer,v.byteOffset,v.byteLength)}
function seal(key,nonce,aad,plain){validate(key,nonce,aad,plain,0);return ownedBuffer(chacha20poly1305(key,nonce,aad).encrypt(plain))}
function open(key,nonce,aad,blob){validate(key,nonce,aad,blob,16);return ownedBuffer(chacha20poly1305(key,nonce,aad).decrypt(blob))}
module.exports={seal,open};
