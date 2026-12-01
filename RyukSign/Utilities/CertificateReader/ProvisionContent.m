#import "ProvisionContent.h"
#include <openssl/cms.h>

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
