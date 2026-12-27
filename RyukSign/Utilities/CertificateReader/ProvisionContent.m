#import "ProvisionContent.h"
#include <openssl/cms.h>
#include <openssl/pkcs12.h>

NSData *RSProvisionContent(NSData *envelope) {
	if (!envelope.length || envelope.length > LONG_MAX) return nil;
	const unsigned char *start = envelope.bytes, *cursor = start;
	CMS_ContentInfo *cms = d2i_CMS_ContentInfo(NULL, &cursor, (long)envelope.length);
	if (!cms) return nil;
	NSData *result = nil;
	if (cursor == start + envelope.length && OBJ_obj2nid(CMS_get0_type(cms)) == NID_pkcs7_signed &&
		OBJ_obj2nid(CMS_get0_eContentType(cms)) == NID_pkcs7_data) {
		ASN1_OCTET_STRING **content = CMS_get0_content(cms);
		if (content && *content && ASN1_STRING_length(*content) > 0) {
			result = [NSData dataWithBytes:ASN1_STRING_get0_data(*content) length:(NSUInteger)ASN1_STRING_length(*content)];
		}
	}
	CMS_ContentInfo_free(cms);
	return result;
}

NSData *RSIdentityLeafDER(NSData *data, NSString *passphrase) {
	if (!data.length || data.length > LONG_MAX || !passphrase.UTF8String ||
		strlen(passphrase.UTF8String) != [passphrase lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return nil;
	const unsigned char *start = data.bytes, *cursor = start;
	PKCS12 *container = d2i_PKCS12(NULL, &cursor, (long)data.length);
	if (!container) return nil;
	EVP_PKEY *key = NULL;
	X509 *leaf = NULL;
	NSData *result = nil;
	if (cursor == start + data.length && PKCS12_mac_present(container) &&
		PKCS12_parse(container, passphrase.UTF8String, &key, &leaf, NULL) == 1 &&
		key && leaf && X509_check_private_key(leaf, key) == 1) {
		unsigned char *der = NULL;
		int length = i2d_X509(leaf, &der);
		if (length > 0) result = [NSData dataWithBytes:der length:(NSUInteger)length];
		OPENSSL_free(der);
	}
	X509_free(leaf);
	EVP_PKEY_free(key);
	PKCS12_free(container);
	return result;
}
