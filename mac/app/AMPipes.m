/*
 * How the launcher and this native part talk.
 *
 * Two named pipes in a private temporary folder, whose path the launcher gets
 * in AUDITIONM_UI_DIR:
 *
 *   req  the launcher writes one request per line: a verb, then fields
 *        separated by tabs. A line break inside a field travels as \036.
 *   rep  for a question, this part writes one line with the answer.
 *
 * Named pipes rather than inherited descriptors, so nothing stays open in the
 * launcher between requests and nothing leaks into the programs it starts.
 */
#import "AM.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

@interface AMPipes ()
@property (atomic) NSInteger generation;
@end

@implementation AMPipes {
    NSString *_requestPath;
    NSString *_replyPath;
    void (^_handler)(NSArray<NSString *> *);
    dispatch_queue_t _replyQueue;
}

- (BOOL)startWithHandler:(void (^)(NSArray<NSString *> *))handler {
    char folder[PATH_MAX];
    int written = snprintf(folder, sizeof(folder), "%s/auditionm-ui.XXXXXX",
                           NSTemporaryDirectory().fileSystemRepresentation);
    if (written < 0 || (size_t)written >= sizeof(folder) || mkdtemp(folder) == NULL) {
        return NO;
    }
    _directory = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:folder length:strlen(folder)];
    _requestPath = [_directory stringByAppendingPathComponent:@"req"];
    _replyPath = [_directory stringByAppendingPathComponent:@"rep"];
    if (mkfifo(_requestPath.fileSystemRepresentation, 0600) != 0 ||
        mkfifo(_replyPath.fileSystemRepresentation, 0600) != 0) {
        return NO;
    }
    /* Read and write, so the pipe never reports "no more writers". */
    int fd = open(_requestPath.fileSystemRepresentation, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        return NO;
    }
    _handler = [handler copy];
    _replyQueue = dispatch_queue_create("auditionm.ui.replies", DISPATCH_QUEUE_SERIAL);
    NSThread *reader = [[NSThread alloc] initWithBlock:^{
      [self readRequests:fd];
    }];
    reader.name = @"launcher requests";
    [reader start];
    return YES;
}

- (void)readRequests:(int)fd {
    NSMutableData *pending = [NSMutableData data];
    char buffer[4096];
    for (;;) {
        ssize_t count = read(fd, buffer, sizeof(buffer));
        if (count < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (count == 0) {
            usleep(50000);
            continue;
        }
        [pending appendBytes:buffer length:(NSUInteger)count];
        for (;;) @autoreleasepool {
            const char *bytes = pending.bytes;
            const char *end = memchr(bytes, '\n', pending.length);
            if (end == NULL) {
                break;
            }
            NSUInteger length = (NSUInteger)(end - bytes);
            NSString *line = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
            [pending replaceBytesInRange:NSMakeRange(0, length + 1) withBytes:NULL length:0];
            if (line.length == 0) {
                continue;
            }
            NSMutableArray<NSString *> *fields = [NSMutableArray array];
            for (NSString *field in [line componentsSeparatedByString:@"\t"]) {
                [fields addObject:[field stringByReplacingOccurrencesOfString:@"\x1e" withString:@"\n"]];
            }
            void (^handler)(NSArray<NSString *> *) = _handler;
            dispatch_async(dispatch_get_main_queue(), ^{
              handler(fields);
            });
        }
    }
    close(fd);
}

- (void)reply:(NSString *)text {
    NSString *line = [[text stringByReplacingOccurrencesOfString:@"\n" withString:@"\x1e"]
        stringByAppendingString:@"\n"];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSString *path = _replyPath;
    NSInteger generation = self.generation;
    dispatch_async(_replyQueue, ^{
      /* The launcher opens its end before it asks; wait a while in case it is slow. */
      int fd = -1;
      for (int attempt = 0; attempt < 1500 && fd < 0; attempt++) {
          if (self.generation != generation) {
              return;
          }
          fd = open(path.fileSystemRepresentation, O_WRONLY | O_NONBLOCK | O_CLOEXEC);
          if (fd < 0) {
              usleep(20000);
          }
      }
      if (fd < 0) {
          return;
      }
      int flags = fcntl(fd, F_GETFL);
      if (flags >= 0) {
          fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
      }
      const char *bytes = data.bytes;
      size_t left = data.length;
      while (left > 0) {
          ssize_t count = write(fd, bytes, left);
          if (count < 0) {
              if (errno == EINTR) {
                  continue;
              }
              break;
          }
          bytes += count;
          left -= (size_t)count;
      }
      close(fd);
    });
}

- (void)forgetReplies {
    self.generation = self.generation + 1;
}

- (void)remove {
    if (_directory == nil) {
        return;
    }
    unlink(_requestPath.fileSystemRepresentation);
    unlink(_replyPath.fileSystemRepresentation);
    rmdir(_directory.fileSystemRepresentation);
}

@end
