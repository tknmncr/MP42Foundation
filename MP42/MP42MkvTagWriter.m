//
//  MP42MkvTagWriter.m
//  MP42Foundation
//

#import "MP42MkvTagWriter.h"

#import "MP42MkvTagWriter+Internal.h"

#import "MP42MatroskaTagMapping.h"
#import "MP42Metadata.h"
#import "MP42MetadataItem.h"
#import "MP42MetadataFormat.h"
#import "MP42Image.h"
#import "MP42Track.h"
#import "MP42Track+Private.h"
#import "MP42SubtitleTrack.h"
#import "MP42ChapterTrack.h"
#import "MP42Languages.h"

#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdlib.h>
#include <sys/stat.h>

static const uint64_t kMkvChunkSize = 4 * 1024 * 1024;

// MP42MkvKidKind / MP42MkvKid / MP42MkvFile / MP42MkvFieldEdit are declared
// in MP42MkvTagWriter+Internal.h so the remuxer can share them.

@implementation MP42MkvKid

- (uint64_t)oldTotal
{
    return self.el.totalSize;
}

@end

@implementation MP42MkvFile
@end

@implementation MP42MkvFieldEdit
@end

@interface MP42MkvTagWriter ()
{
    NSURL *_URL;
    volatile BOOL _cancelled;
    uint64_t _fileSize;
}
@end

@implementation MP42MkvTagWriter

- (instancetype)initWithURL:(NSURL *)URL
{
    self = [super init];
    if (self) {
        _URL = [URL copy];
    }
    return self;
}

- (NSURL *)fileURL
{
    return _URL;
}

- (void)cancel
{
    _cancelled = YES;
}

#pragma mark - Errors

static NSError *MkvError(MP42MkvError code, NSString *format, ...)
{
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    return [MP42Ebml errorWithCode:code message:@"%@", message];
}

#pragma mark - Entry point

- (BOOL)writeMetadata:(MP42Metadata *)metadata error:(NSError **)outError
{
    return [self writeMetadata:metadata tracks:nil error:outError];
}

- (BOOL)writeMetadata:(MP42Metadata *)metadata tracks:(NSArray<MP42Track *> *)tracks error:(NSError **)outError
{
    _cancelled = NO;

    MP42EbmlScanner *scanner = [MP42EbmlScanner scannerWithURL:_URL error:outError];
    if (!scanner) {
        return NO;
    }

    _fileSize = scanner.fileSize;

    if (![self checkStalenessWithError:outError]) {
        return NO;
    }

    MP42MkvFile *file = [self scanFile:scanner error:outError];
    if (!file) {
        return NO;
    }

    // Build the new Tags payload (modeled groups + carried-through originals).
    NSData *newTagsPayload = [self buildTagsPayloadForMetadata:metadata file:file error:outError];
    if (!newTagsPayload) {
        return NO;
    }

    BOOL tagsShouldExist = newTagsPayload.length > 0;
    BOOL tagsChanged;
    if (tagsShouldExist) {
        tagsChanged = !file.tags || ![newTagsPayload isEqualToData:file.tags.payload];
    } else {
        tagsChanged = file.tags != nil; // nothing to write: remove the old element
    }

    // Cover art handling: rebuild Attachments only when the cover actually changed.
    NSData *newAttPayload = nil;
    BOOL attChanged = NO, attShouldExist = NO;
    if (![self buildAttachmentsPayloadForMetadata:metadata
                                             file:file
                                          payload:&newAttPayload
                                          changed:&attChanged
                                     shouldExist:&attShouldExist
                                            error:outError]) {
        return NO;
    }

    // Per-track field edits (name / language / enabled / subtitle forced).
    NSData *newTracksPayload = nil;
    BOOL tracksChanged = NO;
    if (tracks.count > 0) {
        if (![self buildTracksPayloadForTracks:tracks
                                          file:file
                                       payload:&newTracksPayload
                                       changed:&tracksChanged
                                         error:outError]) {
            return NO;
        }
    }

    if (!tagsChanged && !attChanged && !tracksChanged) {
        return YES; // nothing to do
    }

    return [self rewriteFile:scanner
                        file:file
            newTagsPayload:tagsChanged ? newTagsPayload : nil
             tagsShouldExist:tagsShouldExist
           newAttPayload:attChanged ? newAttPayload : nil
            attShouldExist:attShouldExist
          newTracksPayload:tracksChanged ? newTracksPayload : nil
                     error:outError];
}

- (BOOL)checkStalenessWithError:(NSError **)outError
{
    if (self.expectedFileSize == 0 && self.expectedModificationDate == nil) {
        return YES;
    }

    struct stat st;
    if (stat(_URL.fileSystemRepresentation, &st) != 0) {
        if (outError) {
            *outError = MkvError(MP42MkvErrorStaleFile, @"%@ no longer exists", _URL.lastPathComponent);
        }
        return NO;
    }

    if (self.expectedFileSize != 0 && (uint64_t)st.st_size != self.expectedFileSize) {
        if (outError) {
            *outError = MkvError(MP42MkvErrorStaleFile,
                                 @"%@ changed on disk since it was opened", _URL.lastPathComponent);
        }
        return NO;
    }

    if (self.expectedModificationDate) {
        NSDate *mtime = [NSDate dateWithTimeIntervalSince1970:st.st_mtimespec.tv_sec];
        if (fabs([mtime timeIntervalSinceDate:self.expectedModificationDate]) > 1.0) {
            if (outError) {
                *outError = MkvError(MP42MkvErrorStaleFile,
                                     @"%@ changed on disk since it was opened", _URL.lastPathComponent);
            }
            return NO;
        }
    }

    return YES;
}

#pragma mark - Scanning

- (MP42MkvFile *)scanFile:(MP42EbmlScanner *)scanner error:(NSError **)outError
{
    NSArray<MP42EbmlElement *> *top = [scanner scanChildrenFrom:0
                                                         length:MP42EbmlScanToEnd
                                                          error:outError];
    if (!top) {
        return nil;
    }

    NSMutableArray<MP42EbmlElement *> *segments = [NSMutableArray array];
    for (MP42EbmlElement *el in top) {
        if (el.identifier == MP42MkvElementSegment) {
            [segments addObject:el];
        }
    }

    if (segments.count == 0) {
        *outError = MkvError(MP42MkvErrorParse, @"%@ is not a Matroska file", _URL.lastPathComponent);
        return nil;
    }
    if (segments.count > 1) {
        *outError = MkvError(MP42MkvErrorUnsupported,
                             @"%@ contains multiple segments (chained files); tagging it is not supported",
                             _URL.lastPathComponent);
        return nil;
    }

    MP42EbmlElement *segment = segments.firstObject;

    MP42MkvFile *file = [[MP42MkvFile alloc] init];
    file.segment = segment;
    file.segmentSizeUnknown = segment.sizeIsUnknown;
    file.segDataStart = segment.dataStart;
    file.segDataLen = segment.sizeIsUnknown ? (scanner.fileSize - segment.dataStart) : segment.dataSize;

    NSArray<MP42EbmlElement *> *elements = [scanner scanChildrenFrom:segment.dataStart
                                                              length:file.segDataLen
                                                               error:outError];
    if (!elements || elements.count == 0) {
        if (elements && outError) {
            *outError = MkvError(MP42MkvErrorParse, @"%@ contains an empty segment", _URL.lastPathComponent);
        }
        return nil;
    }

    NSMutableArray<MP42MkvKid *> *kids = [NSMutableArray array];
    NSMutableArray<MP42MkvKid *> *seekHeads = [NSMutableArray array];
    NSMutableArray<MP42MkvKid *> *cues = [NSMutableArray array];

    for (NSUInteger i = 0; i < elements.count; i++) {
        MP42EbmlElement *el = elements[i];

        MP42MkvKid *kid = [[MP42MkvKid alloc] init];
        kid.el = el;
        kid.relStart = el.start - segment.dataStart;

        switch (el.identifier) {
            case MP42MkvElementTags:
                if (file.tags) {
                    *outError = MkvError(MP42MkvErrorUnsupported, @"%@ contains multiple Tags elements", _URL.lastPathComponent);
                    return nil;
                }
                kid.kind = MP42MkvKidTags;
                file.tags = kid;
                break;

            case MP42MkvElementAttachments:
                if (file.attachments) {
                    *outError = MkvError(MP42MkvErrorUnsupported, @"%@ contains multiple Attachments elements", _URL.lastPathComponent);
                    return nil;
                }
                kid.kind = MP42MkvKidAttachments;
                file.attachments = kid;
                break;

            case MP42MkvElementTracks:
                if (file.tracks) {
                    *outError = MkvError(MP42MkvErrorUnsupported, @"%@ contains multiple Tracks elements", _URL.lastPathComponent);
                    return nil;
                }
                kid.kind = MP42MkvKidTracks;
                file.tracks = kid;
                break;

            case MP42MkvElementSeekHead:
                kid.kind = MP42MkvKidSeekHead;
                [seekHeads addObject:kid];
                break;

            case MP42MkvElementCues:
                kid.kind = MP42MkvKidCues;
                [cues addObject:kid];
                break;

            case MP42MkvElementCluster:
                kid.kind = MP42MkvKidCluster;
                if (!file.firstCluster) {
                    file.firstCluster = kid;
                }
                break;

            default:
                kid.kind = MP42MkvKidKeep;
                break;
        }

        if (el.sizeIsUnknown) {
            // Only the trailing child may have an unknown size (streamed
            // files: the final cluster). Anything else we refuse to touch.
            BOOL isLast = (i == elements.count - 1);
            if (!isLast || kid.kind != MP42MkvKidCluster) {
                *outError = MkvError(MP42MkvErrorUnsupported,
                                     @"%@ contains an unknown-size element 0x%x we cannot rewrite",
                                     _URL.lastPathComponent, el.identifier);
                return nil;
            }
        }

        // Load payloads for the elements we plan to rewrite.
        if (kid.kind == MP42MkvKidTags || kid.kind == MP42MkvKidAttachments ||
            kid.kind == MP42MkvKidTracks ||
            kid.kind == MP42MkvKidSeekHead || kid.kind == MP42MkvKidCues) {
            kid.payload = [scanner readAtOffset:el.dataStart length:el.dataSize error:outError];
            if (!kid.payload) {
                return nil;
            }
        }

        [kids addObject:kid];
    }

    file.kids = kids;
    file.seekHeads = seekHeads;
    file.cues = cues;
    return file;
}

#pragma mark - Tags serialization

// A modeled/mapped tag value as it should appear in TagString.
static NSString *MP42MkvStringFromValue(id value)
{
    if (!value || value == [NSNull null]) {
        return nil;
    }
    if ([value isKindOfClass:NSString.class]) {
        NSString *string = (NSString *)value;
        return string.length ? string : nil;
    }
    if ([value isKindOfClass:NSNumber.class]) {
        return [(NSNumber *)value stringValue];
    }
    if ([value isKindOfClass:NSArray.class]) {
        // Person fields (Cast, Director, Screenwriters, …) are StringArray in
        // the model; join with the same ", " separator
        // -[MP42MetadataItem stringFromStringArray:] uses, so the importer's
        // comma-split reads the list back verbatim.
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (id element in (NSArray *)value) {
            NSString *part = MP42MkvStringFromValue(element);
            if (part.length) {
                [parts addObject:part];
            }
        }
        return parts.count ? [parts componentsJoinedByString:@", "] : nil;
    }
    if ([value isKindOfClass:NSDate.class]) {
        static NSDateFormatter *formatter;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            formatter = [[NSDateFormatter alloc] init];
            formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
            formatter.dateFormat = @"yyyy-MM-dd";
        });
        return [formatter stringFromDate:(NSDate *)value];
    }
    return nil;
}

// Legacy 3-char ISO-639-2/B TagLanguage, written only when the item carries
// one and it is not the implicit default "und".
static NSString *MP42MkvTagLanguageOfItem(MP42MetadataItem *item)
{
    NSString *tag = item.extendedLanguageTag;
    if (tag.length != 3) {
        return nil;
    }
    for (NSUInteger i = 0; i < 3; i++) {
        unichar c = [tag characterAtIndex:i];
        BOOL alpha = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
        if (!alpha) {
            return nil;
        }
    }
    tag = tag.lowercaseString;
    if ([tag isEqualToString:@"und"]) {
        return nil; // the spec default
    }
    return tag;
}

static void MP42MkvAppendSimpleTag(NSMutableData *out, NSString *name, NSString *value, NSString *language)
{
    NSMutableData *payload = [NSMutableData data];
    [MP42Ebml appendStringElement:MP42MkvElementTagName string:name to:payload];
    if (language) {
        [MP42Ebml appendStringElement:MP42MkvElementTagLanguage string:language to:payload];
    }
    [MP42Ebml appendStringElement:MP42MkvElementTagString string:value to:payload];
    [MP42Ebml appendElement:MP42MkvElementSimpleTag payload:payload to:out];
}

// Subdata of a whole element (header + payload) within a scanned buffer.
static NSData *MP42MkvBufferSlice(NSData *buffer, MP42EbmlElement *el, uint64_t regionEnd)
{
    uint64_t end = [MP42Ebml payloadEndForElement:el regionEnd:regionEnd];
    return [buffer subdataWithRange:NSMakeRange((NSUInteger)el.start, (NSUInteger)(end - el.start))];
}

- (NSData *)buildTagsPayloadForMetadata:(MP42Metadata *)metadata
                                   file:(MP42MkvFile *)file
                                  error:(NSError **)outError
{
    NSMutableArray<NSData *> *foreignGroups = [NSMutableArray array]; // whole Tag elements, verbatim
    NSMutableArray<NSData *> *otherTagsChildren = [NSMutableArray array]; // unknown direct children of Tags
    NSMutableDictionary<NSNumber *, NSMutableArray<NSData *> *> *carry = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSMutableArray<NSData *> *> *extras = [NSMutableDictionary dictionary];
    NSMutableArray<NSDictionary *> *trackSpecials = [NSMutableArray array]; // PART_NUMBER/TOTAL_PARTS, deferred

    void (^addCarry)(NSInteger, NSData *) = ^(NSInteger level, NSData *raw) {
        NSNumber *key = @(level);
        NSMutableArray *bucket = carry[key];
        if (!bucket) {
            bucket = [NSMutableArray array];
            carry[key] = bucket;
        }
        [bucket addObject:raw];
    };
    void (^addExtra)(NSInteger, NSData *) = ^(NSInteger level, NSData *raw) {
        NSNumber *key = @(level);
        NSMutableArray *bucket = extras[key];
        if (!bucket) {
            bucket = [NSMutableArray array];
            extras[key] = bucket;
        }
        [bucket addObject:raw];
    };

    if (file.tags) {
        NSData *tagsBuf = file.tags.payload;
        uint64_t tagsEnd = tagsBuf.length;

        NSArray<MP42EbmlElement *> *groups = [MP42Ebml scanBuffer:tagsBuf from:0 length:MP42EbmlScanToEnd error:outError];
        if (!groups) {
            *outError = MkvError(MP42MkvErrorUnsupported,
                                 @"Existing tags in %@ could not be parsed (%@); refusing to overwrite them",
                                 _URL.lastPathComponent, (*outError).localizedDescription);
            return nil;
        }

        for (MP42EbmlElement *group in groups) {
            if (group.identifier != MP42MkvElementTag || group.sizeIsUnknown) {
                [otherTagsChildren addObject:MP42MkvBufferSlice(tagsBuf, group, tagsEnd)];
                continue;
            }

            NSArray<MP42EbmlElement *> *groupKids = [MP42Ebml scanBuffer:tagsBuf
                                                                    from:group.dataStart
                                                                  length:group.dataSize
                                                                   error:outError];
            if (!groupKids) {
                *outError = MkvError(MP42MkvErrorUnsupported,
                                     @"A tag group in %@ could not be parsed; refusing to overwrite it",
                                     _URL.lastPathComponent);
                return nil;
            }

            // Classify: modelled (global/part/movie/season/collection with
            // only a TargetTypeValue) or foreign (UID targets, chapter/scene/
            // shot levels, ambiguous targets).
            BOOL foreign = NO;
            BOOL levelFound = NO;
            NSInteger level = MP42MkvTargetGlobal;
            NSMutableArray<MP42EbmlElement *> *simpleTags = [NSMutableArray array];
            NSMutableArray<NSData *> *groupExtras = [NSMutableArray array];

            for (MP42EbmlElement *gk in groupKids) {
                if (gk.sizeIsUnknown) {
                    foreign = YES;
                    break;
                }

                if (gk.identifier == MP42MkvElementTargets) {
                    NSArray<MP42EbmlElement *> *targetKids = [MP42Ebml scanBuffer:tagsBuf
                                                                             from:gk.dataStart
                                                                           length:gk.dataSize
                                                                            error:NULL];
                    if (!targetKids) {
                        foreign = YES;
                        break;
                    }
                    for (MP42EbmlElement *tk in targetKids) {
                        if (tk.identifier == MP42MkvElementTargetTypeValue && !tk.sizeIsUnknown && !levelFound) {
                            NSData *levelData = [tagsBuf subdataWithRange:NSMakeRange((NSUInteger)tk.dataStart, (NSUInteger)tk.dataSize)];
                            level = (NSInteger)[MP42Ebml unsignedIntValueAt:levelData.bytes length:levelData.length];
                            levelFound = YES;
                        } else if (tk.identifier == MP42MkvElementTargetType) {
                            // human-readable level name; dropped on rewrite, harmless
                        } else {
                            foreign = YES; // track/chapter/edition/attachment UIDs or unknown target kinds
                            break;
                        }
                    }
                    if (foreign) {
                        break;
                    }
                } else if (gk.identifier == MP42MkvElementSimpleTag) {
                    [simpleTags addObject:gk];
                } else {
                    [groupExtras addObject:MP42MkvBufferSlice(tagsBuf, gk, tagsEnd)];
                }
            }

            if (!foreign && !MP42MkvTargetLevelIsModeled(level)) {
                foreign = YES;
            }

            if (foreign) {
                [foreignGroups addObject:MP42MkvBufferSlice(tagsBuf, group, tagsEnd)];
                continue;
            }

            NSDictionary<NSString *, NSString *> *map = MP42MkvSimpleTagMapForTargetLevel(level);
            NSInteger bucket;
            switch (level) {
                case MP42MkvTargetGlobal:
                case MP42MkvTargetPart:
                case MP42MkvTargetSeason:
                case MP42MkvTargetCollection: bucket = level; break;
                default:                       bucket = MP42MkvTargetMovie; break;
            }

            for (MP42EbmlElement *st in simpleTags) {
                NSData *stRaw = MP42MkvBufferSlice(tagsBuf, st, tagsEnd);

                NSArray<MP42EbmlElement *> *stKids = [MP42Ebml scanBuffer:tagsBuf
                                                                     from:st.dataStart
                                                                   length:st.dataSize
                                                                    error:NULL];
                NSString *name = nil;
                BOOL hasString = NO;
                for (MP42EbmlElement *sk in stKids) {
                    if (sk.identifier == MP42MkvElementTagName && !name && !sk.sizeIsUnknown) {
                        NSData *nameData = [tagsBuf subdataWithRange:NSMakeRange((NSUInteger)sk.dataStart, (NSUInteger)sk.dataSize)];
                        name = [[NSString alloc] initWithData:nameData encoding:NSUTF8StringEncoding];
                    } else if (sk.identifier == MP42MkvElementTagString) {
                        hasString = YES;
                    }
                }

                BOOL consumed = (name && map[name] && hasString);

                // PART_NUMBER/TOTAL_PARTS are regenerated from TrackNumber
                // and TVSeason (which are themselves read from these tags);
                // whether the originals are consumed depends on the model,
                // so defer the decision until after all groups are scanned.
                // This mirroring keeps saves idempotent: exactly the tags
                // the writer cannot regenerate are carried through.
                if (!consumed && hasString &&
                    ([name isEqualToString:@"PART_NUMBER"] || [name isEqualToString:@"TOTAL_PARTS"])) {
                    [trackSpecials addObject:@{ @"bucket": @(bucket),
                                                @"name": name,
                                                @"raw": stRaw }];
                    continue;
                }

                if (!consumed) {
                    addCarry(bucket, stRaw); // unmapped name, missing value, or binary tag: keep verbatim
                }
            }

            for (NSData *raw in groupExtras) {
                addExtra(bucket, raw);
            }
        }
    }

    // What the writer will regenerate from the model, mirrored exactly so
    // each original PART_NUMBER/TOTAL_PARTS is either reproduced or carried.
    MP42MetadataItem *trackItem = [metadata metadataItemsFilteredByIdentifier:MP42MetadataKeyTrackNumber].firstObject;
    NSArray *trackArray = [trackItem.arrayValue isKindOfClass:NSArray.class] ? trackItem.arrayValue : nil;
    NSInteger modelTrack = trackArray.count > 0 && [trackArray[0] respondsToSelector:@selector(intValue)] ? [trackArray[0] intValue] : 0;
    NSInteger modelTotal = trackArray.count > 1 && [trackArray[1] respondsToSelector:@selector(intValue)] ? [trackArray[1] intValue] : 0;
    NSInteger modelSeason = [metadata metadataItemsFilteredByIdentifier:MP42MetadataKeyTVSeason].firstObject.numberValue.intValue;
    // The file stores a single movie-level PART_NUMBER; the importer fills
    // both TrackNumber and TVEpisodeNumber from it, so mirror that here:
    // TrackNumber wins, TVEpisodeNumber is the fallback (the app also keeps
    // the two model items in sync when the user edits either one).
    NSInteger modelEpisode = [metadata metadataItemsFilteredByIdentifier:MP42MetadataKeyTVEpisodeNumber].firstObject.numberValue.intValue;
    NSInteger modelPart = modelTrack > 0 ? modelTrack : modelEpisode;

    for (NSDictionary *entry in trackSpecials) {
        NSInteger bucket = [entry[@"bucket"] integerValue];
        NSString *tagName = entry[@"name"];
        BOOL regenerated;
        if (bucket == MP42MkvTargetSeason) {
            regenerated = [tagName isEqualToString:@"PART_NUMBER"] && modelSeason > 0;
        } else if (bucket == MP42MkvTargetMovie) {
            regenerated = ([tagName isEqualToString:@"PART_NUMBER"] && modelPart > 0) ||
                          ([tagName isEqualToString:@"TOTAL_PARTS"] && modelTotal > 0);
        } else {
            regenerated = NO; // e.g. collection/group level originals: keep verbatim
        }
        if (!regenerated) {
            addCarry(bucket, entry[@"raw"]);
        }
    }

    NSMutableData *out = [NSMutableData data];

    NSArray<NSNumber *> *levelOrder = @[ @(MP42MkvTargetCollection),
                                         @(MP42MkvTargetSeason),
                                         @(MP42MkvTargetMovie),
                                         @(MP42MkvTargetPart),
                                         @(MP42MkvTargetGlobal) ];

    // Keys with a canonical home level, skipped in other groups.
    NSSet *collectionSkip = [NSSet setWithObject:MP42MetadataKeyCopyright];
    NSSet *seasonSkip = [NSSet setWithObjects:MP42MetadataKeySeriesDescription,
                                              MP42MetadataKeyReleaseDate, nil];

    for (NSNumber *levelNumber in levelOrder) {
        NSInteger level = levelNumber.integerValue;
        NSInteger bucket = level;

        NSMutableData *groupPayload = [NSMutableData data];
        NSUInteger simpleTagCount = 0;

        if (level != MP42MkvTargetGlobal) {
            NSMutableData *targets = [NSMutableData data];
            NSMutableData *levelValue = [NSMutableData data];
            [MP42Ebml appendUnsignedInt:(uint64_t)level width:1 to:levelValue];
            [MP42Ebml appendElement:MP42MkvElementTargetTypeValue payload:levelValue to:targets];
            [MP42Ebml appendElement:MP42MkvElementTargets payload:targets to:groupPayload];
        }

        // Mapped values (movie/season/collection groups only; part and
        // global groups are regenerated carry-only, their mapped values all
        // live in the movie group).
        if (level == MP42MkvTargetCollection || level == MP42MkvTargetSeason || level == MP42MkvTargetMovie) {
            NSArray<MP42MkvTagPair *> *pairs = MP42MkvWritePairsForTargetLevel(level);
            NSSet *skip = (level == MP42MkvTargetCollection) ? collectionSkip
                      : (level == MP42MkvTargetSeason) ? seasonSkip
                      : [NSSet set];

            for (MP42MkvTagPair *pair in pairs) {
                if ([skip containsObject:pair.metadataKey]) {
                    continue;
                }
                MP42MetadataItem *item = [metadata metadataItemsFilteredByIdentifier:pair.metadataKey].firstObject;
                NSString *value = MP42MkvStringFromValue(item.value);
                if (!value) {
                    continue;
                }
                MP42MkvAppendSimpleTag(groupPayload, pair.simpleTagName, value, MP42MkvTagLanguageOfItem(item));
                simpleTagCount++;
            }

            if (level == MP42MkvTargetMovie && (modelPart > 0 || modelTotal > 0)) {
                // [track, total] (or TVEpisodeNumber fallback) -> PART_NUMBER /
                // TOTAL_PARTS (the importer reads these back into
                // TrackNumber/TVEpisodeNumber).
                if (modelPart > 0) {
                    MP42MkvAppendSimpleTag(groupPayload, @"PART_NUMBER", [@(modelPart) stringValue], nil);
                    simpleTagCount++;
                }
                if (modelTotal > 0) {
                    MP42MkvAppendSimpleTag(groupPayload, @"TOTAL_PARTS", [@(modelTotal) stringValue], nil);
                    simpleTagCount++;
                }
            }
        }

        NSArray<NSData *> *carried = carry[@(bucket)];
        NSArray<NSData *> *groupExtra = extras[@(bucket)];
        for (NSData *raw in carried) {
            [groupPayload appendData:raw];
            simpleTagCount++;
        }
        for (NSData *raw in groupExtra) {
            [groupPayload appendData:raw];
        }

        if (simpleTagCount > 0) {
            [MP42Ebml appendElement:MP42MkvElementTag payload:groupPayload to:out];
        }
    }

    for (NSData *raw in otherTagsChildren) {
        [out appendData:raw];
    }
    for (NSData *raw in foreignGroups) {
        [out appendData:raw];
    }

    return out;
}

#pragma mark - Attachments / cover art

- (BOOL)buildAttachmentsPayloadForMetadata:(MP42Metadata *)metadata
                                      file:(MP42MkvFile *)file
                                   payload:(NSData **)outPayload
                                   changed:(BOOL *)outChanged
                              shouldExist:(BOOL *)outShouldExist
                                     error:(NSError **)outError
{
    *outChanged = NO;
    *outShouldExist = file.attachments != nil;

    MP42MetadataItem *artItem = [metadata metadataItemsFilteredByIdentifier:MP42MetadataKeyCoverArt].firstObject;
    MP42Image *modelImage = nil;
    if (artItem.value && artItem.value != [NSNull null]) {
        if (![artItem.value isKindOfClass:MP42Image.class]) {
            *outError = MkvError(MP42MkvErrorUnsupported, @"Unsupported artwork type for Matroska tagging");
            return NO;
        }
        modelImage = (MP42Image *)artItem.value;
        if (modelImage.type != MP42_ART_JPEG && modelImage.type != MP42_ART_PNG) {
            *outError = MkvError(MP42MkvErrorUnsupported, @"Matroska cover art must be JPEG or PNG");
            return NO;
        }
    }
    NSData *modelData = modelImage.data;
    if (modelData.length == 0) {
        modelData = nil;
    }

    // Parse the existing attachments (if any). The "cover" is the first
    // image/jpeg|png attachment — exactly what the importer reads.
    NSData *oldCoverData = nil;
    NSMutableArray<NSData *> *otherAttachments = [NSMutableArray array];
    uint64_t maxUID = 0;
    BOOL haveOldCover = NO;

    if (file.attachments) {
        NSData *buf = file.attachments.payload;
        uint64_t regionEnd = buf.length;

        NSArray<MP42EbmlElement *> *files = [MP42Ebml scanBuffer:buf from:0 length:MP42EbmlScanToEnd error:outError];
        if (!files) {
            *outError = MkvError(MP42MkvErrorUnsupported,
                                 @"Existing attachments in %@ could not be parsed; refusing to rewrite them",
                                 _URL.lastPathComponent);
            return NO;
        }

        for (MP42EbmlElement *fileEl in files) {
            if (fileEl.identifier != MP42MkvElementAttachedFile || fileEl.sizeIsUnknown) {
                [otherAttachments addObject:MP42MkvBufferSlice(buf, fileEl, regionEnd)];
                continue;
            }

            NSArray<MP42EbmlElement *> *kids = [MP42Ebml scanBuffer:buf
                                                               from:fileEl.dataStart
                                                             length:fileEl.dataSize
                                                              error:NULL];
            NSString *mime = nil;
            uint64_t uid = 0;
            NSData *fileData = nil;
            for (MP42EbmlElement *k in kids) {
                if (k.sizeIsUnknown) continue;
                if (k.identifier == MP42MkvElementFileMimeType) {
                    NSData *d = [buf subdataWithRange:NSMakeRange((NSUInteger)k.dataStart, (NSUInteger)k.dataSize)];
                    mime = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
                } else if (k.identifier == MP42MkvElementFileUID) {
                    NSData *d = [buf subdataWithRange:NSMakeRange((NSUInteger)k.dataStart, (NSUInteger)k.dataSize)];
                    uid = [MP42Ebml unsignedIntValueAt:d.bytes length:d.length];
                } else if (k.identifier == MP42MkvElementFileData) {
                    fileData = [buf subdataWithRange:NSMakeRange((NSUInteger)k.dataStart, (NSUInteger)k.dataSize)];
                }
            }
            if (uid > maxUID) {
                maxUID = uid;
            }

            BOOL isImage = [mime isEqualToString:@"image/jpeg"] || [mime isEqualToString:@"image/png"];
            if (isImage && !haveOldCover) {
                haveOldCover = YES;
                oldCoverData = fileData;
                // the cover element itself is not copied; rebuilt if needed
            } else {
                [otherAttachments addObject:MP42MkvBufferSlice(buf, fileEl, regionEnd)];
            }
        }
    }

    BOOL same = (!modelData && !oldCoverData) ||
                (modelData && oldCoverData && [modelData isEqualToData:oldCoverData]);
    if (same) {
        return YES; // attachments untouched: fast path or no-op
    }

    NSMutableData *payload = [NSMutableData data];

    if (modelData) {
        BOOL isPng = modelImage.type == MP42_ART_PNG;
        NSMutableData *cover = [NSMutableData data];
        [MP42Ebml appendStringElement:MP42MkvElementFileDescription string:@"cover front" to:cover];
        [MP42Ebml appendStringElement:MP42MkvElementFileName string:(isPng ? @"cover.png" : @"cover.jpg") to:cover];
        [MP42Ebml appendStringElement:MP42MkvElementFileMimeType
                               string:(isPng ? @"image/png" : @"image/jpeg") to:cover];
        [MP42Ebml appendElement:MP42MkvElementFileData payload:modelData to:cover];
        NSMutableData *uidData = [NSMutableData data];
        [MP42Ebml appendUnsignedInt:(maxUID + 1) width:1 to:uidData];
        [MP42Ebml appendElement:MP42MkvElementFileUID payload:uidData to:cover];
        [MP42Ebml appendElement:MP42MkvElementAttachedFile payload:cover to:payload];
    }
    for (NSData *raw in otherAttachments) {
        [payload appendData:raw];
    }

    *outPayload = payload;
    *outChanged = YES;
    *outShouldExist = payload.length > 0;
    return YES;
}

#pragma mark - Track field editing

// Defined with the rewrite engine below.
static NSData *MP42MkvEncodedElement(uint32_t identifier, NSData *payload);

static NSData *MP42MkvUTF8Data(NSString *string)
{
    return [string dataUsingEncoding:NSUTF8StringEncoding];
}

// UTF-8 payload of a string element, trailing NULs trimmed; empty ≙ absent.
static NSString *MP42MkvStringForElement(NSData *buffer, MP42EbmlElement *el)
{
    if (!el || el.sizeIsUnknown || el.dataSize == 0) {
        return nil;
    }
    NSData *data = [buffer subdataWithRange:NSMakeRange((NSUInteger)el.dataStart, (NSUInteger)el.dataSize)];
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    while (length > 0 && bytes[length - 1] == 0) {
        length--;
    }
    if (length == 0) {
        return nil;
    }
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
}

static BOOL MP42MkvFlagForElement(NSData *buffer, MP42EbmlElement *el, BOOL defaultValue)
{
    if (!el || el.sizeIsUnknown || el.dataSize == 0) {
        return defaultValue;
    }
    NSData *data = [buffer subdataWithRange:NSMakeRange((NSUInteger)el.dataStart, (NSUInteger)el.dataSize)];
    return [MP42Ebml unsignedIntValueAt:data.bytes length:data.length] != 0;
}

static MP42MkvFieldEdit *MP42MkvSetEdit(uint32_t appendId, NSData *payload)
{
    MP42MkvFieldEdit *edit = [[MP42MkvFieldEdit alloc] init];
    edit.action = MP42MkvFieldSet;
    edit.appendId = appendId;
    edit.payload = payload;
    return edit;
}

// Rebuilds one TrackEntry with the model's field values substituted; only
// Name / TrackLanguage / LanguageIETF / TrackFlagEnabled / TrackFlagForced
// are ever touched, every other child (and every unedited entry as a whole)
// is copied byte-for-byte. Returns the original bytes when nothing differs.
- (nullable NSData *)editTrackEntry:(MP42EbmlElement *)entry
                             buffer:(NSData *)buffer
                          regionEnd:(uint64_t)regionEnd
                              track:(MP42Track *)track
                              error:(NSError **)outError
{
    NSData *original = MP42MkvBufferSlice(buffer, entry, regionEnd);

    uint64_t entryEnd = entry.dataStart + entry.dataSize;
    NSArray<MP42EbmlElement *> *kids = [MP42Ebml scanBuffer:buffer
                                                       from:entry.dataStart
                                                     length:entry.dataSize
                                                      error:outError];
    if (!kids) {
        *outError = MkvError(MP42MkvErrorUnsupported,
                             @"A track in %@ could not be parsed; refusing to rewrite it",
                             _URL.lastPathComponent);
        return nil;
    }
    for (MP42EbmlElement *kid in kids) {
        if (kid.sizeIsUnknown) {
            *outError = MkvError(MP42MkvErrorUnsupported,
                                 @"A track in %@ contains an unknown-size element we cannot rewrite",
                                 _URL.lastPathComponent);
            return nil;
        }
    }

    MP42EbmlElement *nameEl = nil, *langEl = nil, *ietfEl = nil, *enabledEl = nil, *forcedEl = nil;
    for (MP42EbmlElement *kid in kids) {
        switch (kid.identifier) {
            case MP42MkvElementTrackName:
                if (!nameEl) nameEl = kid;
                break;
            case MP42MkvElementTrackLanguage:
            case MP42MkvElementTrackLanguageSpec: // same ISO value, newer spec id
                if (!langEl) langEl = kid;
                break;
            case MP42MkvElementTrackLanguageIETF:
                if (!ietfEl) ietfEl = kid;
                break;
            case MP42MkvElementTrackFlagEnabled:
                if (!enabledEl) enabledEl = kid;
                break;
            case MP42MkvElementTrackFlagForced:
                if (!forcedEl) forcedEl = kid;
                break;
            default:
                break;
        }
    }

    // Effective current values, computed exactly like MP42MkvImporter reads
    // them, so an untouched model never registers as a change.
    NSString *currentName = MP42MkvStringForElement(buffer, nameEl);
    NSString *currentIETF = MP42MkvStringForElement(buffer, ietfEl);
    NSString *currentLang3 = MP42MkvStringForElement(buffer, langEl);
    if (currentLang3.length != 3) {
        currentLang3 = nil;
    }

    MP42Languages *langs = MP42Languages.defaultManager;
    NSString *currentLanguage = currentIETF ? [langs normalizedExtendedTag:currentIETF]
                              : [langs extendedTagForISO_639_2b:(currentLang3 ?: @"")];
    BOOL currentEnabled = MP42MkvFlagForElement(buffer, enabledEl, YES);
    BOOL currentForced = MP42MkvFlagForElement(buffer, forcedEl, NO);

    NSMutableDictionary<NSNumber *, MP42MkvFieldEdit *> *edits = [NSMutableDictionary dictionary];

    // Name: the localized default label is expressed by the element's absence.
    NSString *targetName = track.name;
    if ([targetName isEqualToString:[track defaultName]]) {
        targetName = nil;
    }
    BOOL nameSame = (!targetName && !currentName) ||
                    (targetName && currentName && [targetName isEqualToString:currentName]);
    if (!nameSame) {
        if (targetName) {
            edits[@(MP42MkvElementTrackName)] = MP42MkvSetEdit(MP42MkvElementTrackName, MP42MkvUTF8Data(targetName));
        } else if (nameEl) {
            MP42MkvFieldEdit *drop = [[MP42MkvFieldEdit alloc] init];
            drop.action = MP42MkvFieldDrop;
            edits[@(MP42MkvElementTrackName)] = drop;
        }
    }

    // Language: always a TrackLanguage 3-tag; LanguageIETF only for extended
    // tags that carry a region ("eng-US"), mirroring what mkvmerge writes.
    NSString *targetLanguage = track.language ?: @"und";
    if (![targetLanguage isEqualToString:currentLanguage]) {
        edits[@(MP42MkvElementTrackLanguage)] =
            MP42MkvSetEdit(MP42MkvElementTrackLanguage, MP42MkvUTF8Data([langs ISO_639_2CodeForExtendedTag:targetLanguage]));

        BOOL hasRegion = [targetLanguage rangeOfString:@"-"].location != NSNotFound;
        if (hasRegion) {
            NSString *ietfTag = [targetLanguage stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
            if (!currentIETF || ![ietfTag isEqualToString:currentIETF]) {
                edits[@(MP42MkvElementTrackLanguageIETF)] =
                    MP42MkvSetEdit(MP42MkvElementTrackLanguageIETF, MP42MkvUTF8Data(ietfTag));
            }
        } else if (ietfEl) {
            MP42MkvFieldEdit *drop = [[MP42MkvFieldEdit alloc] init];
            drop.action = MP42MkvFieldDrop;
            edits[@(MP42MkvElementTrackLanguageIETF)] = drop;
        }
    }

    if (track.isEnabled != currentEnabled) {
        NSMutableData *flag = [NSMutableData data];
        [MP42Ebml appendUnsignedInt:(track.isEnabled ? 1 : 0) width:1 to:flag];
        edits[@(MP42MkvElementTrackFlagEnabled)] = MP42MkvSetEdit(MP42MkvElementTrackFlagEnabled, flag);
    }

    if ([track isKindOfClass:MP42SubtitleTrack.class]) {
        BOOL targetForced = ((MP42SubtitleTrack *)track).allSamplesAreForced;
        if (targetForced != currentForced) {
            NSMutableData *flag = [NSMutableData data];
            [MP42Ebml appendUnsignedInt:(targetForced ? 1 : 0) width:1 to:flag];
            edits[@(MP42MkvElementTrackFlagForced)] = MP42MkvSetEdit(MP42MkvElementTrackFlagForced, flag);
        }
    }

    if (edits.count == 0) {
        return original;
    }

    static NSDictionary<NSNumber *, NSNumber *> *sFieldKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sFieldKeys = @{ @(MP42MkvElementTrackName): @(MP42MkvElementTrackName),
                        @(MP42MkvElementTrackLanguage): @(MP42MkvElementTrackLanguage),
                        @(MP42MkvElementTrackLanguageSpec): @(MP42MkvElementTrackLanguage),
                        @(MP42MkvElementTrackLanguageIETF): @(MP42MkvElementTrackLanguageIETF),
                        @(MP42MkvElementTrackFlagEnabled): @(MP42MkvElementTrackFlagEnabled),
                        @(MP42MkvElementTrackFlagForced): @(MP42MkvElementTrackFlagForced) };
    });

    NSMutableData *payload = [NSMutableData data];
    NSMutableSet<NSNumber *> *handled = [NSMutableSet set];
    for (MP42EbmlElement *kid in kids) {
        NSNumber *key = sFieldKeys[@(kid.identifier)];
        MP42MkvFieldEdit *edit = key ? edits[key] : nil;
        if (!edit) {
            [payload appendData:MP42MkvBufferSlice(buffer, kid, entryEnd)];
        } else if (edit.action == MP42MkvFieldDrop) {
            [handled addObject:key]; // every occurrence disappears
        } else if (![handled containsObject:key]) {
            // Replace in place, preserving the original element id (a newer
            // spec 0x447A language id is normalized to the practical 0x22B59C).
            uint32_t writeId = (kid.identifier == MP42MkvElementTrackLanguageSpec)
                             ? MP42MkvElementTrackLanguage : kid.identifier;
            [MP42Ebml appendElement:writeId payload:edit.payload to:payload];
            [handled addObject:key];
        } // Set: later duplicates are dropped

    }

    // Fields the file never carried: append (EBML readers key by id; the
    // documented ordering inside a TrackEntry is advisory).
    for (NSNumber *key in edits) {
        MP42MkvFieldEdit *edit = edits[key];
        if (edit.action == MP42MkvFieldSet && ![handled containsObject:key]) {
            [MP42Ebml appendElement:edit.appendId payload:edit.payload to:payload];
            [handled addObject:key];
        }
    }

    return MP42MkvEncodedElement(MP42MkvElementTrackEntry, payload);
}

// Rebuilds the whole Tracks payload from the model's per-track field values.
// Model tracks map to TrackEntry elements by file order; chapter tracks (a
// Subler-only concept) are skipped.
- (BOOL)buildTracksPayloadForTracks:(NSArray<MP42Track *> *)modelTracks
                               file:(MP42MkvFile *)file
                            payload:(NSData **)outPayload
                            changed:(BOOL *)outChanged
                              error:(NSError **)outError
{
    *outChanged = NO;
    *outPayload = nil;

    if (!file.tracks) {
        *outError = MkvError(MP42MkvErrorUnsupported,
                             @"%@ has no Tracks element to edit", _URL.lastPathComponent);
        return NO;
    }

    NSMutableArray<MP42Track *> *realTracks = [NSMutableArray array];
    for (MP42Track *track in modelTracks) {
        if (![track isMemberOfClass:MP42ChapterTrack.class]) {
            [realTracks addObject:track];
        }
    }

    NSData *buf = file.tracks.payload;
    uint64_t regionEnd = buf.length;
    NSArray<MP42EbmlElement *> *kids = [MP42Ebml scanBuffer:buf from:0 length:MP42EbmlScanToEnd error:outError];
    if (!kids) {
        *outError = MkvError(MP42MkvErrorUnsupported,
                             @"The tracks in %@ could not be parsed; refusing to rewrite them",
                             _URL.lastPathComponent);
        return NO;
    }

    NSUInteger entryCount = 0;
    for (MP42EbmlElement *kid in kids) {
        if (kid.identifier == MP42MkvElementTrackEntry) {
            entryCount++;
        }
    }
    if (entryCount != realTracks.count) {
        *outError = MkvError(MP42MkvErrorUnsupported,
                             @"%@ contains %lu tracks but the document has %lu; revert the document before saving",
                             _URL.lastPathComponent, (unsigned long)entryCount, (unsigned long)realTracks.count);
        return NO;
    }

    NSMutableData *out = [NSMutableData data];
    NSUInteger modelIndex = 0;
    for (MP42EbmlElement *kid in kids) {
        if (kid.identifier == MP42MkvElementTrackEntry && !kid.sizeIsUnknown) {
            NSData *edited = [self editTrackEntry:kid
                                           buffer:buf
                                        regionEnd:regionEnd
                                            track:realTracks[modelIndex]
                                            error:outError];
            modelIndex++;
            if (!edited) {
                return NO;
            }
            [out appendData:edited];
        } else {
            if (kid.identifier == MP42MkvElementTrackEntry) {
                modelIndex++; // copied verbatim, alignment still advances
            }
            [out appendData:MP42MkvBufferSlice(buf, kid, regionEnd)];
        }
    }

    *outPayload = out;
    *outChanged = ![out isEqualToData:buf];
    return YES;
}

#pragma mark - Rewrite engine

static const uint64_t kMkvNoPosition = UINT64_MAX;

static NSUInteger MP42MkvIdWidth(uint32_t identifier)
{
    if (identifier >= 0x10000000u) return 4;
    if (identifier >= 0x200000u)   return 3;
    if (identifier >= 0x4000u)     return 2;
    return 1;
}

// Number of bytes a kid occupies in the rewritten file (plan domain:
// offsets relative to the segment data start, which is also the origin
// SeekHead and Cues positions use — so header-width changes cancel out).
static uint64_t MP42MkvKidNewTotal(MP42MkvKid *kid)
{
    if (kid.removed) {
        return 0;
    }
    if (kid.pendingPayload) {
        NSUInteger idW = MP42MkvIdWidth(kid.el.identifier);
        return idW + [MP42Ebml encodedLengthForSizeValue:kid.pendingPayload.length] + kid.pendingPayload.length;
    }
    if (kid.materializeUnknown) {
        NSUInteger idW = MP42MkvIdWidth(kid.el.identifier);
        return idW + [MP42Ebml encodedLengthForSizeValue:kid.el.dataSize] + kid.el.dataSize;
    }
    return kid.oldTotal;
}

static NSData *MP42MkvEncodedElement(uint32_t identifier, NSData *payload)
{
    NSMutableData *data = [NSMutableData data];
    [MP42Ebml appendElement:identifier payload:payload to:data];
    return data;
}

// MP42MkvPosMapper is declared in MP42MkvTagWriter+Internal.h.

#pragma mark Low-level I/O helpers

- (BOOL)writeData:(NSData *)data
               fd:(int)fd
           offset:(uint64_t)offset
            error:(NSError **)outError
{
    const uint8_t *bytes = data.bytes;
    uint64_t done = 0;

    while (done < data.length) {
        if (_cancelled) {
            if (outError) {
                *outError = MkvError(MP42MkvErrorCancelled, @"cancelled");
            }
            return NO;
        }
        ssize_t n = pwrite(fd, bytes + done, (size_t)(data.length - done), (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            if (outError) {
                *outError = MkvError(MP42MkvErrorWriteFailed, @"Write error (%d)", errno);
            }
            return NO;
        }
        done += (uint64_t)n;
    }
    return YES;
}

// Copies `length` bytes from the source file into the output at *outOffset,
// advancing the output cursor. Progress is reported against totalEstimate.
- (BOOL)copyFromScanner:(MP42EbmlScanner *)scanner
                 source:(uint64_t)sourceAbs
                 length:(uint64_t)length
                   toFD:(int)outFd
              outOffset:(uint64_t *)outOffset
          totalEstimate:(uint64_t)totalEstimate
                  error:(NSError **)outError
{
    uint64_t done = 0;
    while (done < length) {
        if (_cancelled) {
            if (outError) {
                *outError = MkvError(MP42MkvErrorCancelled, @"cancelled");
            }
            return NO;
        }
        uint64_t chunkLen = MIN(kMkvChunkSize, length - done);
        NSData *chunk = [scanner readAtOffset:sourceAbs + done length:chunkLen error:outError];
        if (!chunk) {
            return NO;
        }
        if (![self writeData:chunk fd:outFd offset:*outOffset error:outError]) {
            return NO;
        }
        *outOffset += chunkLen;
        done += chunkLen;

        if (self.progressHandler && totalEstimate > 0) {
            self.progressHandler(MIN(0.99, (double)*outOffset / (double)totalEstimate));
        }
    }
    return YES;
}

- (BOOL)appendData:(NSData *)data
              toFD:(int)fd
         outOffset:(uint64_t *)outOffset
             error:(NSError **)outError
{
    if (![self writeData:data fd:fd offset:*outOffset error:outError]) {
        return NO;
    }
    *outOffset += data.length;
    return YES;
}

#pragma mark Fast path

// Slack = the element's own extent plus any immediately following Void
// elements, plus (when the element is the last child) any zero padding at
// the tail of the segment.
- (uint64_t)voidSlackAfterKid:(MP42MkvKid *)kid inFile:(MP42MkvFile *)file
{
    NSUInteger idx = [file.kids indexOfObjectIdenticalTo:kid];
    if (idx == NSNotFound) {
        return 0;
    }

    // The region the replacement may span is the element's own extent plus
    // any immediately-following contiguous Void elements (and, for the last
    // element, trailing zero padding inside the segment).
    uint64_t cursor = kid.relStart + kid.oldTotal; // end of the element itself
    uint64_t slack = kid.oldTotal;                 // its extent is reusable
    NSUInteger j = idx + 1;
    for (; j < file.kids.count; j++) {
        MP42MkvKid *next = file.kids[j];
        if (next.el.identifier != MP42MkvElementVoid) {
            break;
        }
        slack += next.oldTotal;
        cursor = next.relStart + next.oldTotal;
    }
    if (j == file.kids.count && cursor < file.segDataLen) {
        slack += file.segDataLen - cursor;
    }
    return slack;
}

- (BOOL)seekHeadsReferenceElement:(uint32_t)identifier file:(MP42MkvFile *)file
{
    for (MP42MkvKid *kid in file.seekHeads) {
        NSArray<MP42EbmlElement *> *seeks = [MP42Ebml scanBuffer:kid.payload from:0 length:MP42EbmlScanToEnd error:NULL];
        for (MP42EbmlElement *seek in seeks) {
            if (seek.identifier != MP42MkvElementSeek || seek.sizeIsUnknown) {
                continue;
            }
            NSArray<MP42EbmlElement *> *parts = [MP42Ebml scanBuffer:kid.payload from:seek.dataStart length:seek.dataSize error:NULL];
            for (MP42EbmlElement *part in parts) {
                if (part.identifier == MP42MkvElementSeekID && !part.sizeIsUnknown && part.dataSize <= 4) {
                    NSData *idData = [kid.payload subdataWithRange:NSMakeRange((NSUInteger)part.dataStart, (NSUInteger)part.dataSize)];
                    if ([MP42Ebml idValueAt:idData.bytes length:idData.length] == identifier) {
                        return YES;
                    }
                }
            }
        }
    }
    return NO;
}

// Builds the complete region bytes (element + Void filler) for an in-place
// rewrite of `kid`, sized to absorb exactly the element extent plus trailing
// Void slack. Returns NO when the new content does not fit.
- (BOOL)buildFastRegionForKid:(MP42MkvKid *)kid
                   newPayload:(NSData *)payload
                      removed:(BOOL)removed
                         file:(MP42MkvFile *)file
                     outBytes:(NSData **)outBytes
{
    uint64_t slack = [self voidSlackAfterKid:kid inFile:file];
    NSMutableData *bytes = [NSMutableData data];
    uint64_t newTotal = 0;

    if (!removed && payload.length > 0) {
        NSUInteger idW = MP42MkvIdWidth(kid.el.identifier);
        NSUInteger oldSizeW = kid.el.headerSize - idW;
        NSUInteger canonW = [MP42Ebml encodedLengthForSizeValue:payload.length];
        NSUInteger sizeW = MAX(oldSizeW, canonW);
        if (sizeW > 8) {
            return NO;
        }
        [MP42Ebml appendId:kid.el.identifier to:bytes];
        [MP42Ebml appendSize:payload.length width:sizeW to:bytes];
        [bytes appendData:payload];
        newTotal = (uint64_t)sizeW + idW + payload.length;
    }

    if (newTotal > slack) {
        return NO;
    }
    uint64_t filler = slack - newTotal;
    if (filler == 1) {
        return NO; // cannot represent a single spare byte
    }
    if (filler > 0) {
        [MP42Ebml appendVoidOfLength:filler to:bytes];
    }

    *outBytes = bytes;
    return YES;
}

- (BOOL)fastPathWriteFile:(MP42MkvFile *)file
             tagsRegionBytes:(NSData *)tagsRegionBytes
                attRegionBytes:(NSData *)attRegionBytes
          tracksRegionBytes:(NSData *)tracksRegionBytes
            tagsInsertBytes:(NSData *)tagsInsertBytes
           attInsertBytes:(NSData *)attInsertBytes
           newSegDataSize:(uint64_t)newSegDataSize
              segSizeWidth:(NSUInteger)segSizeWidth
                 appendRel:(uint64_t)appendRel
                     error:(NSError **)outError
{
    int fd = open(_URL.fileSystemRepresentation, O_WRONLY);
    if (fd < 0) {
        if (outError) {
            *outError = MkvError(MP42MkvErrorWriteFailed, @"Cannot open %@ for writing (%d)", _URL.lastPathComponent, errno);
        }
        return NO;
    }

    BOOL ok = YES;

    if (ok && file.tags && tagsRegionBytes) {
        ok = [self writeData:tagsRegionBytes fd:fd offset:file.tags.el.start error:outError];
    }
    if (ok && file.attachments && attRegionBytes) {
        ok = [self writeData:attRegionBytes fd:fd offset:file.attachments.el.start error:outError];
    }
    if (ok && file.tracks && tracksRegionBytes) {
        ok = [self writeData:tracksRegionBytes fd:fd offset:file.tracks.el.start error:outError];
    }
    if (ok && attInsertBytes.length + tagsInsertBytes.length > 0) {
        uint64_t cursor = file.segDataStart + appendRel;
        if (attInsertBytes) {
            ok = [self writeData:attInsertBytes fd:fd offset:cursor error:outError];
            cursor += attInsertBytes.length;
        }
        if (ok && tagsInsertBytes) {
            ok = [self writeData:tagsInsertBytes fd:fd offset:cursor error:outError];
        }
    }
    if (ok && newSegDataSize != UINT64_MAX) {
        NSMutableData *patch = [NSMutableData data];
        [MP42Ebml appendSize:newSegDataSize width:segSizeWidth to:patch];
        ok = [self writeData:patch fd:fd offset:file.segment.start + MP42MkvIdWidth(MP42MkvElementSegment) error:outError];
    }

    if (ok) {
        fsync(fd);
    }
    close(fd);

    if (ok && self.progressHandler) {
        self.progressHandler(1.0);
    }
    return ok;
}

#pragma mark SeekHead / Cues rewriting

- (NSData *)rebuildSeekHead:(NSData *)payload
                        map:(MP42MkvPosMapper)map         // nil = identity, no drops
             addTagsEntryRel:(uint64_t)addTagsRel         // kMkvNoPosition = nothing to add
      addAttachmentsEntryRel:(uint64_t)addAttRel
                       error:(NSError **)outError
{
    NSArray<MP42EbmlElement *> *kids = [MP42Ebml scanBuffer:payload from:0 length:MP42EbmlScanToEnd error:NULL];
    if (!kids) {
        *outError = MkvError(MP42MkvErrorUnsupported, @"A SeekHead in %@ could not be parsed", _URL.lastPathComponent);
        return nil;
    }

    NSMutableData *out = [NSMutableData data];
    BOOL hasTagsEntry = NO, hasAttachmentsEntry = NO;

    for (MP42EbmlElement *seek in kids) {
        if (seek.identifier != MP42MkvElementSeek || seek.sizeIsUnknown) {
            [out appendData:MP42MkvBufferSlice(payload, seek, payload.length)];
            continue;
        }

        NSArray<MP42EbmlElement *> *parts = [MP42Ebml scanBuffer:payload from:seek.dataStart length:seek.dataSize error:NULL];
        if (!parts) {
            *outError = MkvError(MP42MkvErrorUnsupported, @"A Seek entry in %@ could not be parsed", _URL.lastPathComponent);
            return nil;
        }

        NSData *targetIDRaw = nil;
        uint64_t position = 0;
        NSMutableData *extras = [NSMutableData data];

        for (MP42EbmlElement *part in parts) {
            if (part.identifier == MP42MkvElementSeekID && !part.sizeIsUnknown && !targetIDRaw) {
                targetIDRaw = [payload subdataWithRange:NSMakeRange((NSUInteger)part.dataStart, (NSUInteger)part.dataSize)];
            } else if (part.identifier == MP42MkvElementSeekPosition && !part.sizeIsUnknown) {
                NSData *posData = [payload subdataWithRange:NSMakeRange((NSUInteger)part.dataStart, (NSUInteger)part.dataSize)];
                position = [MP42Ebml unsignedIntValueAt:posData.bytes length:posData.length];
            } else {
                [extras appendData:MP42MkvBufferSlice(payload, part, payload.length)];
            }
        }

        if (!targetIDRaw || targetIDRaw.length > 4) {
            // Not a target we can reason about: preserve verbatim.
            [out appendData:MP42MkvBufferSlice(payload, seek, payload.length)];
            continue;
        }

        uint32_t targetID = [MP42Ebml idValueAt:targetIDRaw.bytes length:targetIDRaw.length];
        if (targetID == MP42MkvElementTags) {
            hasTagsEntry = YES;
        } else if (targetID == MP42MkvElementAttachments) {
            hasAttachmentsEntry = YES;
        }

        BOOL drop = NO;
        uint64_t newPosition = map ? map(position, &drop) : position;
        if (drop) {
            continue;
        }

        NSMutableData *seekPayload = [NSMutableData data];
        [MP42Ebml appendElement:MP42MkvElementSeekID payload:targetIDRaw to:seekPayload];
        NSMutableData *posData = [NSMutableData data];
        [MP42Ebml appendUnsignedInt:newPosition width:8 to:posData];
        [MP42Ebml appendElement:MP42MkvElementSeekPosition payload:posData to:seekPayload];
        [seekPayload appendData:extras];
        [MP42Ebml appendElement:MP42MkvElementSeek payload:seekPayload to:out];
    }

    // Add index entries for elements we know exist now but are not indexed
    // yet. Positions are relative to the segment data start; entries are
    // fixed-width 8 so the SeekHead size is layout-independent.
    if (addTagsRel != kMkvNoPosition && !hasTagsEntry) {
        [out appendData:[self encodedSeekEntryForID:MP42MkvElementTags position:addTagsRel]];
    }
    if (addAttRel != kMkvNoPosition && !hasAttachmentsEntry) {
        [out appendData:[self encodedSeekEntryForID:MP42MkvElementAttachments position:addAttRel]];
    }

    return out;
}

- (NSData *)encodedSeekEntryForID:(uint32_t)identifier position:(uint64_t)position
{
    NSMutableData *idData = [NSMutableData data];
    [MP42Ebml appendId:identifier to:idData];
    NSMutableData *posData = [NSMutableData data];
    [MP42Ebml appendUnsignedInt:position width:8 to:posData];

    NSMutableData *seekPayload = [NSMutableData data];
    [MP42Ebml appendElement:MP42MkvElementSeekID payload:idData to:seekPayload];
    [MP42Ebml appendElement:MP42MkvElementSeekPosition payload:posData to:seekPayload];
    return MP42MkvEncodedElement(MP42MkvElementSeek, seekPayload);
}

- (NSData *)rebuildCues:(NSData *)payload
                  delta:(int64_t)delta
                  error:(NSError **)outError
{
    NSArray<MP42EbmlElement *> *kids = [MP42Ebml scanBuffer:payload from:0 length:MP42EbmlScanToEnd error:NULL];
    if (!kids) {
        *outError = MkvError(MP42MkvErrorUnsupported, @"The Cues element in %@ could not be parsed", _URL.lastPathComponent);
        return nil;
    }

    NSMutableData *out = [NSMutableData data];

    for (MP42EbmlElement *cuePoint in kids) {
        if (cuePoint.identifier != MP42MkvElementCuePoint || cuePoint.sizeIsUnknown) {
            [out appendData:MP42MkvBufferSlice(payload, cuePoint, payload.length)];
            continue;
        }

        NSArray<MP42EbmlElement *> *parts = [MP42Ebml scanBuffer:payload from:cuePoint.dataStart length:cuePoint.dataSize error:NULL];
        if (!parts) {
            *outError = MkvError(MP42MkvErrorUnsupported, @"A CuePoint in %@ could not be parsed", _URL.lastPathComponent);
            return nil;
        }

        NSMutableData *pointPayload = [NSMutableData data];
        for (MP42EbmlElement *part in parts) {
            if (part.identifier == MP42MkvElementCueTrackPositions && !part.sizeIsUnknown) {
                NSArray<MP42EbmlElement *> *subParts = [MP42Ebml scanBuffer:payload from:part.dataStart length:part.dataSize error:NULL];
                if (!subParts) {
                    *outError = MkvError(MP42MkvErrorUnsupported, @"A CueTrackPositions in %@ could not be parsed", _URL.lastPathComponent);
                    return nil;
                }

                NSMutableData *positionsPayload = [NSMutableData data];
                for (MP42EbmlElement *sub in subParts) {
                    if (sub.identifier == MP42MkvElementCueClusterPosition && !sub.sizeIsUnknown) {
                        NSData *posData = [payload subdataWithRange:NSMakeRange((NSUInteger)sub.dataStart, (NSUInteger)sub.dataSize)];
                        int64_t newValue = (int64_t)[MP42Ebml unsignedIntValueAt:posData.bytes length:posData.length] + delta;
                        if (newValue < 0) {
                            *outError = MkvError(MP42MkvErrorUnsupported, @"Corrupt Cues in %@ (position before segment start)", _URL.lastPathComponent);
                            return nil;
                        }
                        NSMutableData *fixed = [NSMutableData data];
                        [MP42Ebml appendUnsignedInt:(uint64_t)newValue width:8 to:fixed];
                        [MP42Ebml appendElement:MP42MkvElementCueClusterPosition payload:fixed to:positionsPayload];
                    } else {
                        // CueTime stays, CueRelativePosition is cluster-relative
                        // and unaffected, track numbers and anything else raw.
                        [positionsPayload appendData:MP42MkvBufferSlice(payload, sub, payload.length)];
                    }
                }
                [MP42Ebml appendElement:MP42MkvElementCueTrackPositions payload:positionsPayload to:pointPayload];
            } else {
                [pointPayload appendData:MP42MkvBufferSlice(payload, part, payload.length)];
            }
        }
        [MP42Ebml appendElement:MP42MkvElementCuePoint payload:pointPayload to:out];
    }

    return out;
}

#pragma mark Slow path

- (BOOL)rewriteFile:(MP42EbmlScanner *)scanner
               file:(MP42MkvFile *)file
    newTagsPayload:(NSData *)newTags
   tagsShouldExist:(BOOL)tagsShouldExist
     newAttPayload:(NSData *)newAtt
    attShouldExist:(BOOL)attShouldExist
  newTracksPayload:(NSData *)newTracks
             error:(NSError **)outError
{
    BOOL tagsRemove  = file.tags && !tagsShouldExist;
    BOOL tagsReplace = file.tags && tagsShouldExist && newTags != nil;
    BOOL tagsInsert  = !file.tags && tagsShouldExist;
    BOOL attRemove   = file.attachments && !attShouldExist;
    BOOL attReplace  = file.attachments && attShouldExist && newAtt != nil;
    BOOL attInsert   = !file.attachments && attShouldExist;

    // Inserted element bytes; order when appending: Attachments then Tags.
    NSData *attInsertBytes = attInsert ? MP42MkvEncodedElement(MP42MkvElementAttachments, newAtt) : nil;
    NSData *tagsInsertBytes = tagsInsert ? MP42MkvEncodedElement(MP42MkvElementTags, newTags) : nil;
    uint64_t appendedTotal = attInsertBytes.length + tagsInsertBytes.length;

    //
    // ---- Fast path attempt ----
    //

    // A removal with live SeekHead entries pointing at it would leave the
    // entries dangling; that needs the slow path's entry rewriting.
    BOOL removalNeedsSeekHeads =
        (tagsRemove && [self seekHeadsReferenceElement:MP42MkvElementTags file:file]) ||
        (attRemove && [self seekHeadsReferenceElement:MP42MkvElementAttachments file:file]);

    BOOL fast = !removalNeedsSeekHeads;
    NSData *tagsRegionBytes = nil, *attRegionBytes = nil, *tracksRegionBytes = nil;

    if (fast && tagsReplace) {
        fast = [self buildFastRegionForKid:file.tags newPayload:newTags removed:NO file:file outBytes:&tagsRegionBytes];
    }
    if (fast && tagsRemove) {
        fast = [self buildFastRegionForKid:file.tags newPayload:nil removed:YES file:file outBytes:&tagsRegionBytes];
    }
    if (fast && attReplace) {
        fast = [self buildFastRegionForKid:file.attachments newPayload:newAtt removed:NO file:file outBytes:&attRegionBytes];
    }
    if (fast && attRemove) {
        fast = [self buildFastRegionForKid:file.attachments newPayload:nil removed:YES file:file outBytes:&attRegionBytes];
    }
    if (fast && newTracks) {
        // Tracks is never inserted or removed, only replaced.
        fast = [self buildFastRegionForKid:file.tracks newPayload:newTracks removed:NO file:file outBytes:&tracksRegionBytes];
    }

    // Append-insertions are also in-place when the segment size stays
    // patchable at its current width and nothing depends on the old EOF.
    uint64_t appendRel = 0;
    uint64_t fastNewSegSize = UINT64_MAX;
    NSUInteger fastSegSizeWidth = 0;

    if (fast && appendedTotal > 0) {
        MP42MkvKid *lastKid = file.kids.lastObject;
        if (file.segmentSizeUnknown || lastKid.el.sizeIsUnknown) {
            fast = NO;
        } else {
            appendRel = lastKid.relStart + lastKid.oldTotal;
            // Trailing zero padding inside the segment is overwritten.
            fastNewSegSize = appendRel + appendedTotal;
            NSUInteger segIdW = MP42MkvIdWidth(MP42MkvElementSegment);
            NSUInteger oldSegSizeW = file.segment.headerSize - segIdW;
            if ([MP42Ebml encodedLengthForSizeValue:fastNewSegSize] > oldSegSizeW) {
                fast = NO;
            } else {
                fastSegSizeWidth = oldSegSizeW;
            }
        }
    }

    if (fast) {
        return [self fastPathWriteFile:file
                      tagsRegionBytes:tagsRegionBytes
                       attRegionBytes:attRegionBytes
                     tracksRegionBytes:tracksRegionBytes
                     tagsInsertBytes:tagsInsertBytes
                    attInsertBytes:attInsertBytes
                     newSegDataSize:fastNewSegSize
                       segSizeWidth:fastSegSizeWidth
                          appendRel:appendRel
                              error:outError];
    }

    //
    // ---- Slow path ----
    //

    // Rewriting Cues that precede the first cluster would need a recursive
    // position fixup; no real muxer does this, so refuse instead.
    if (file.firstCluster) {
        for (MP42MkvKid *kid in file.cues) {
            if (kid.relStart < file.firstCluster.relStart) {
                *outError = MkvError(MP42MkvErrorUnsupported,
                                     @"%@ has Cues before its first Cluster; tagging it is not supported",
                                     _URL.lastPathComponent);
                return NO;
            }
        }
    }

    if (file.tags) {
        if (tagsReplace) {
            file.tags.pendingPayload = newTags;
        } else if (tagsRemove) {
            file.tags.removed = YES;
        }
    }
    if (file.attachments) {
        if (attReplace) {
            file.attachments.pendingPayload = newAtt;
        } else if (attRemove) {
            file.attachments.removed = YES;
        }
    }
    if (file.tracks && newTracks) {
        file.tracks.pendingPayload = newTracks;
    }

    if (appendedTotal > 0) {
        MP42MkvKid *lastKid = file.kids.lastObject;
        if (lastKid.el.sizeIsUnknown) {
            lastKid.materializeUnknown = YES; // must bound the region we append after
        }
    }

    BOOL tagsExistNow = (file.tags && !file.tags.removed) || tagsInsert;
    BOOL attachmentsExistNow = (file.attachments && !file.attachments.removed) || attInsert;

    // SeekHead pass 1: positions are placeholders, but the entry *set* is
    // already final — entries for removed elements drop in both passes, and
    // entries are added/omitted by the same flags — so the SeekHead size
    // (fixed-width 8 positions) computed here is the size used for layout.
    MP42MkvFile *planRef = file;
    MP42MkvPosMapper dropOnlyMapper = ^uint64_t(uint64_t P, BOOL *drop) {
        for (MP42MkvKid *k in planRef.kids) {
            if (k.relStart <= P && P < k.relStart + k.oldTotal) {
                if (k.removed && drop) {
                    *drop = YES;
                }
                break;
            }
        }
        return P;
    };

    BOOL firstSeekHead = YES;
    for (MP42MkvKid *kid in file.seekHeads) {
        NSData *rebuilt = [self rebuildSeekHead:kid.payload
                                            map:dropOnlyMapper
                                addTagsEntryRel:(firstSeekHead && tagsExistNow) ? 0 : kMkvNoPosition
                         addAttachmentsEntryRel:(firstSeekHead && attachmentsExistNow) ? 0 : kMkvNoPosition
                                          error:outError];
        if (!rebuilt) {
            return NO;
        }
        kid.pendingPayload = rebuilt;
        firstSeekHead = NO;
    }

    // Clusters shift by the net size change of everything before them; only
    // then do Cues need rewriting.
    int64_t deltaClusters = 0;
    if (file.firstCluster) {
        for (MP42MkvKid *kid in file.kids) {
            if (kid.relStart >= file.firstCluster.relStart) {
                break;
            }
            deltaClusters += (int64_t)MP42MkvKidNewTotal(kid) - (int64_t)kid.oldTotal;
        }
    }
    if (deltaClusters != 0) {
        for (MP42MkvKid *kid in file.cues) {
            kid.pendingPayload = [self rebuildCues:kid.payload delta:deltaClusters error:outError];
            if (!kid.pendingPayload) {
                return NO;
            }
        }
    }

    // Layout pass: assign plan-domain starts (relative to data start).
    uint64_t cur = 0;
    for (MP42MkvKid *kid in file.kids) {
        kid.newStart = cur;
        cur += MP42MkvKidNewTotal(kid);
    }
    uint64_t attAppendRel = kMkvNoPosition, tagsAppendRel = kMkvNoPosition;
    if (attInsertBytes) {
        attAppendRel = cur;
        cur += attInsertBytes.length;
    }
    if (tagsInsertBytes) {
        tagsAppendRel = cur;
        cur += tagsInsertBytes.length;
    }
    uint64_t childrenEnd = cur;

    // Position mapper over the finished layout.
    MP42MkvFile *fileRef = file;
    MP42MkvPosMapper mapper = ^uint64_t(uint64_t P, BOOL *drop) {
        MP42MkvKid *containing = nil;
        for (MP42MkvKid *k in fileRef.kids) {
            if (k.relStart <= P) {
                containing = k;
            } else {
                break;
            }
        }
        if (!containing || P >= containing.relStart + containing.oldTotal) {
            return P; // points into padding we keep out of the math
        }
        if (containing.removed) {
            if (drop) {
                *drop = YES;
            }
            return 0;
        }
        return containing.newStart + (P - containing.relStart);
    };

    // SeekHead pass 2: real positions. Byte-identical in size to pass 1.
    firstSeekHead = YES;
    for (MP42MkvKid *kid in file.seekHeads) {
        NSData *rebuilt = [self rebuildSeekHead:kid.payload
                                            map:mapper
                                addTagsEntryRel:(firstSeekHead && tagsExistNow)
                                    ? (file.tags ? file.tags.newStart : tagsAppendRel) : kMkvNoPosition
                         addAttachmentsEntryRel:(firstSeekHead && attachmentsExistNow)
                                    ? (file.attachments ? file.attachments.newStart : attAppendRel) : kMkvNoPosition
                                          error:outError];
        if (!rebuilt) {
            return NO;
        }
        kid.pendingPayload = rebuilt;
        firstSeekHead = NO;
    }

    // Segment header.
    NSUInteger segIdW = MP42MkvIdWidth(MP42MkvElementSegment);
    NSUInteger oldSegSizeW = file.segment.headerSize - segIdW;
    uint64_t newSegDataSize = childrenEnd;
    NSUInteger newSegSizeW = file.segmentSizeUnknown
        ? [MP42Ebml encodedLengthForSizeValue:newSegDataSize]
        : MAX(oldSegSizeW, [MP42Ebml encodedLengthForSizeValue:newSegDataSize]);
    if (newSegSizeW > 8) {
        *outError = MkvError(MP42MkvErrorUnsupported, @"%@ would grow past the largest addressable segment", _URL.lastPathComponent);
        return NO;
    }
    NSInteger k = (NSInteger)(segIdW + newSegSizeW) - (NSInteger)file.segment.headerSize;
    BOOL segHdrChanged = (newSegDataSize != file.segDataLen) || file.segmentSizeUnknown || k != 0;

    // First byte (plan-domain) that actually changes; everything before is
    // copied verbatim.
    uint64_t splitPoint = k != 0 ? 0 : UINT64_MAX;
    for (MP42MkvKid *kid in file.kids) {
        // Anything rewritten, removed, resized or materialized must lie at
        // or after the split point, even when its size happens to be
        // unchanged (a rewritten SeekHead of identical length still carries
        // new positions and must not be skipped by the prefix copy).
        if (kid.removed || kid.materializeUnknown || kid.pendingPayload != nil ||
            MP42MkvKidNewTotal(kid) != kid.oldTotal) {
            splitPoint = MIN(splitPoint, kid.relStart);
        }
    }
    if (appendedTotal > 0) {
        splitPoint = MIN(splitPoint, childrenEnd - appendedTotal);
    }
    if (splitPoint == UINT64_MAX) {
        splitPoint = 0; // should not happen; be conservative
    }

    //
    // ---- Emit ----
    //

    struct stat origStat;
    if (stat(_URL.fileSystemRepresentation, &origStat) != 0) {
        *outError = MkvError(MP42MkvErrorStaleFile, @"Cannot stat %@", _URL.lastPathComponent);
        return NO;
    }

    NSString *directory = _URL.URLByDeletingLastPathComponent.path;
    NSString *tmpName = [NSString stringWithFormat:@".%@.subler-%u.tmp",
                         _URL.lastPathComponent, (unsigned)arc4random_uniform(UINT32_MAX)];
    NSString *tmpPath = [directory stringByAppendingPathComponent:tmpName];

    int outFd = open([tmpPath fileSystemRepresentation], O_RDWR | O_CREAT | O_TRUNC, origStat.st_mode & 0777);
    if (outFd < 0) {
        *outError = MkvError(MP42MkvErrorWriteFailed, @"Cannot create %@ (%d)", tmpName, errno);
        return NO;
    }

    uint64_t outputSize = (uint64_t)file.segment.start + (segHdrChanged ? (segIdW + newSegSizeW) : file.segment.headerSize) + newSegDataSize;
    BOOL ok = YES;

    // Single sequential output cursor.
    uint64_t outCursor = 0;

    if (segHdrChanged) {
        // Bytes before the Segment element are always identity-copied.
        ok = [self copyFromScanner:scanner source:0 length:file.segment.start toFD:outFd outOffset:&outCursor totalEstimate:outputSize error:outError];
        if (ok) {
            NSMutableData *header = [NSMutableData data];
            [MP42Ebml appendId:MP42MkvElementSegment to:header];
            [MP42Ebml appendSize:newSegDataSize width:newSegSizeW to:header];
            ok = [self appendData:header toFD:outFd outOffset:&outCursor error:outError];
        }
        // Unchanged segment-data prefix, if any.
        if (ok && splitPoint > 0) {
            ok = [self copyFromScanner:scanner source:file.segDataStart length:splitPoint toFD:outFd outOffset:&outCursor totalEstimate:outputSize error:outError];
        }
    } else {
        // EBML header, segment header, and unchanged data prefix in one pass.
        ok = [self copyFromScanner:scanner source:0 length:file.segDataStart + splitPoint toFD:outFd outOffset:&outCursor totalEstimate:outputSize error:outError];
    }

    if (ok) {
        uint64_t cursorRel = splitPoint; // cursor in the OLD file, plan domain
        for (MP42MkvKid *kid in file.kids) {
            uint64_t kidOldEnd = kid.relStart + kid.oldTotal;
            if (kidOldEnd <= splitPoint) {
                continue;
            }

            if (kid.relStart > cursorRel) {
                ok = [self copyFromScanner:scanner
                                    source:file.segDataStart + cursorRel
                                    length:kid.relStart - cursorRel
                                      toFD:outFd
                                 outOffset:&outCursor
                             totalEstimate:outputSize
                                     error:outError];
                if (!ok) break;
            }

            if (kid.removed) {
                // disappears entirely
            } else if (kid.pendingPayload) {
                NSData *element = MP42MkvEncodedElement(kid.el.identifier, kid.pendingPayload);
                ok = [self appendData:element toFD:outFd outOffset:&outCursor error:outError];
            } else if (kid.materializeUnknown) {
                NSMutableData *header = [NSMutableData data];
                [MP42Ebml appendId:kid.el.identifier to:header];
                [MP42Ebml appendSize:kid.el.dataSize to:header];
                ok = [self appendData:header toFD:outFd outOffset:&outCursor error:outError];
                if (ok) {
                    ok = [self copyFromScanner:scanner
                                        source:file.segDataStart + kid.relStart + kid.el.headerSize
                                        length:kid.el.dataSize
                                          toFD:outFd
                                     outOffset:&outCursor
                                 totalEstimate:outputSize
                                         error:outError];
                }
            } else {
                ok = [self copyFromScanner:scanner
                                    source:file.segDataStart + kid.relStart
                                    length:kid.oldTotal
                                      toFD:outFd
                                 outOffset:&outCursor
                             totalEstimate:outputSize
                                     error:outError];
            }

            if (!ok) break;
            cursorRel = kidOldEnd;
        }

        if (ok && attInsertBytes) {
            ok = [self appendData:attInsertBytes toFD:outFd outOffset:&outCursor error:outError];
        }
        if (ok && tagsInsertBytes) {
            ok = [self appendData:tagsInsertBytes toFD:outFd outOffset:&outCursor error:outError];
        }
    }

    if (ok) {
        if (fsync(outFd) != 0) {
            *outError = MkvError(MP42MkvErrorWriteFailed, @"fsync failed (%d)", errno);
            ok = NO;
        }
    }
    close(outFd);

    if (!ok) {
        unlink([tmpPath fileSystemRepresentation]);
        return NO;
    }

    // The source may have changed while we were writing.
    if (![self checkStalenessWithError:outError]) {
        unlink([tmpPath fileSystemRepresentation]);
        return NO;
    }

    NSURL *tmpURL = [NSURL fileURLWithPath:tmpPath];
    NSURL *resultingURL = nil;
    NSError *replaceError = nil;
    if (![[NSFileManager defaultManager] replaceItemAtURL:_URL
                                            withItemAtURL:tmpURL
                                           backupItemName:nil
                                                  options:0
                                         resultingItemURL:&resultingURL
                                                    error:&replaceError]) {
        unlink([tmpPath fileSystemRepresentation]);
        if (outError) {
            *outError = replaceError ?: MkvError(MP42MkvErrorWriteFailed, @"Could not replace %@", _URL.lastPathComponent);
        }
        return NO;
    }

    if (self.progressHandler) {
        self.progressHandler(1.0);
    }
    return YES;
}

@end
