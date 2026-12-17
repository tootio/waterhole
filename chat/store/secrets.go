package store

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
)

// Keys derives everything secret from the one key the operator sets
// (WATERHOLE_CHAT_KEY).
type Keys struct{ root []byte }

func NewKeys(root string) (Keys, error) {
	if len(root) < 32 {
		return Keys{}, errors.New("WATERHOLE_CHAT_KEY is missing or too short; generate one with bin/rails waterhole:chat:key")
	}
	return Keys{[]byte(root)}, nil
}

func (k Keys) derive(purpose string) []byte {
	key, err := hkdf.Key(sha256.New, k.root, nil, "waterhole chat "+purpose, 32)
	if err != nil {
		panic(err) // only for absurd lengths
	}
	return key
}

// News is what proves to Rails that a ping is ours. Rails derives the same one
// (ChatProcess.news_secret).
func (k Keys) News() string { return hex.EncodeToString(k.derive("news")) }

// Account is for what a chat library encrypts itself.
func (k Keys) Account(id int64) []byte { return k.derive(fmt.Sprintf("account %d", id)) }

// seal encrypts for one place: a value moved to another row can't be opened.
func (k Keys) seal(place string, plain []byte) []byte {
	aead := k.aead()
	nonce := make([]byte, aead.NonceSize())
	rand.Read(nonce) // never fails
	return aead.Seal(nonce, nonce, plain, []byte(place))
}

func (k Keys) open(place string, sealed []byte) ([]byte, error) {
	aead := k.aead()
	if len(sealed) < aead.NonceSize() {
		return nil, errors.New("not encrypted")
	}
	plain, err := aead.Open(nil, sealed[:aead.NonceSize()], sealed[aead.NonceSize():], []byte(place))
	if err != nil {
		return nil, fmt.Errorf("can't decrypt %s. WATERHOLE_CHAT_KEY must be the one it was encrypted with; "+
			"if that is lost, drop the chat process's database, restart Waterhole and set up the bots anew: %w", place, err)
	}
	return plain, nil
}

func (k Keys) aead() cipher.AEAD {
	block, err := aes.NewCipher(k.derive("store"))
	if err != nil {
		panic(err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		panic(err)
	}
	return aead
}
