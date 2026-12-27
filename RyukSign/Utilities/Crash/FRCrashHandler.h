//
//  FRCrashHandler.h
//  RyukSign
//

#ifndef FRCrashHandler_h
#define FRCrashHandler_h

void FRCrashHandlerInstall(const char *reportPath, const char *header);
void FRCrashHandlerSetException(const char *text);

#endif
