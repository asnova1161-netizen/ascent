//
//  GameESP.mm
//  Ascent
//
//  Прямой порт ESP-боксов PASTAWARE. Никаких «адаптивных» цепочек Ascent
//  больше нет: список игроков, камера, позиции и 8 углов бокса читаются тем
//  же порядком, что и в разобранном бинаре PASTAWARE.
//
//  Чтение памяти идёт в отдельном HUD-процессе (GameMemory.mm), а сюда только
//  публикуется готовый снимок: HUDOverlayView рисует 12 рёбер по 8 углам.
//

#import "GameESP.h"
#import "GameMemory.h"
#import "HUDHelper.h"
#import <pthread.h>
#import <math.h>
#import <stdio.h>
#import <string.h>
#import <time.h>
#import <stdlib.h>

#pragma mark - Снимок (кадр)

static pthread_mutex_t gSnapshotMutex = PTHREAD_MUTEX_INITIALIZER;
static AscentESPPlayer gSnapshotPlayers[kAscentESPMaxPlayers];
static AscentESPFrame gSnapshotInfo;

static double AscentSharedNumber(NSString *key)
{
    NSString *path = [AscentStateDirectory() stringByAppendingPathComponent:@"ascent.overlay.plist"];
    NSDictionary *values = [NSDictionary dictionaryWithContentsOfFile:path];
    id value = values[key];
    if ([value respondsToSelector:@selector(doubleValue)]) {
        return [value doubleValue];
    }
    return 0.0;
}

int AscentESPGetFrame(AscentESPPlayer *outPlayers, int capacity, AscentESPFrame *outInfo)
{
    if (outInfo == NULL) { return 0; }
    pthread_mutex_lock(&gSnapshotMutex);
    AscentESPFrame copyInfo = gSnapshotInfo;
    int count = 0;
    if (outPlayers != NULL && capacity > 0) {
        count = MIN(gSnapshotInfo.count, capacity);
        if (count > 0) {
            memcpy(outPlayers, gSnapshotPlayers, count * sizeof(AscentESPPlayer));
        }
    }
    pthread_mutex_unlock(&gSnapshotMutex);
    *outInfo = copyInfo;
    return count;
}

static void AscentESPPublish(const AscentESPPlayer *players, int count,
                             BOOL active, const char *status)
{
    pthread_mutex_lock(&gSnapshotMutex);
    gSnapshotInfo.count = count;
    gSnapshotInfo.live = active;
    gSnapshotInfo.frameId++;
    gSnapshotInfo.pid = AscentGamePid();
    if (status != NULL) {
        strncpy(gSnapshotInfo.status, status, sizeof(gSnapshotInfo.status) - 1);
        gSnapshotInfo.status[sizeof(gSnapshotInfo.status) - 1] = 0;
    }
    if (players != NULL && count > 0) {
        memcpy(gSnapshotPlayers, players, count * sizeof(AscentESPPlayer));
    }
    pthread_mutex_unlock(&gSnapshotMutex);
}

#pragma mark - PASTAWARE: константы

// Все RVA — от базы UnityFramework.
static const uint64_t kPWRvaRoot       = 0xB6B1808;  // корень списка игроков
static const uint64_t kPWRvaWorldProbe = 0xB6A3738;  // мир → +0xB8 → [..] → список акторов
static const uint64_t kPWRvaCamera     = 0xB69A878;  // ожидаемый класс камеры

// Половина бокса PASTAWARE: константы 0x10004380c / 0x100043810 = ∓0.35.
static const float kPWBoxHalf = 0.35f;
// Высота головы (0x10002688c → smooth_base(entity, 1.75f)).
static const float kPWHeadOffset = 1.75f;
// Порог глубины из основного цикла (0x100043808).
static const float kPWDepthMin = 0.01f;

static const uint32_t kOffNodeStride = 0x30; // размер TRS-записи трансформа

typedef struct {
    uint64_t base;
    uint64_t root;
    int      rootFlag;      // 0 → +0x40, 1 → +0x50
    uint64_t cameraActor;   // актор «cpd» из build_players
    uint64_t cameraObject;  // [cameraActor+0x10], несёт VP
    uint64_t cameraAtUs;
    int      matrixReady;
    float    matrix[16];
    int      matrixSource;  // 3 = кэш +0xF0, 4 = view × proj
    uint64_t lastLogUs;
    uint32_t nEntries;
    uint32_t nRejected;
    uint32_t nPlayers;
    int      stage;         // где оборвался поиск (для журнала)
} ESPState;

static ESPState gState;

static uint64_t ESPNowUs(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ull + (uint64_t)ts.tv_nsec / 1000ull;
}

#pragma mark - Чтение памяти игры

static BOOL ESPLikePointer(uint64_t address)
{
    return address >= 0x1000001ull && address <= 0x174876E800ull;
}

static uint64_t ESPRead64(uint64_t address)
{
    uint64_t value = 0;
    if (!ESPLikePointer(address)) { return 0; }
    if (!AscentGameRead(address, &value, sizeof(value))) { return 0; }
    return value;
}

static uint32_t ESPRead32(uint64_t address)
{
    uint32_t value = 0;
    if (!ESPLikePointer(address)) { return 0; }
    if (!AscentGameRead(address, &value, sizeof(value))) { return 0; }
    return value;
}

static uint8_t ESPRead8(uint64_t address)
{
    uint8_t value = 0;
    if (!ESPLikePointer(address)) { return 0; }
    if (!AscentGameRead(address, &value, sizeof(value))) { return 0; }
    return value;
}

static BOOL ESPReadBulk(uint64_t address, void *buffer, size_t length)
{
    if (!ESPLikePointer(address)) { return NO; }
    return AscentGameRead(address, buffer, length);
}

// getlist (0x10002dffc). Счётчик просто >= 1 (не «только 1 или 2»).
// Элементы: obj+0x20, если там выровненный указатель, иначе inner+0x20
// при innerCount < 0x2001 && innerCount >= count.
static int PWGetList(uint64_t obj, uint64_t *outElements, uint32_t *outCount)
{
    *outElements = 0;
    *outCount = 0;
    if (!ESPLikePointer(obj)) { return 0; }
    uint32_t count = ESPRead32(obj + 0x18);
    if (count < 1 || count > 0x2000u) { return 0; }

    uint64_t elements = obj + 0x20;
    uint64_t direct = ESPRead64(obj + 0x20);
    if (ESPLikePointer(direct) && (direct & 7) == 0) {
        elements = direct;
    } else {
        uint64_t inner = ESPRead64(obj + 0x10);
        if (ESPLikePointer(inner)) {
            uint32_t innerCount = ESPRead32(inner + 0x18);
            if (innerCount < 0x2001u && innerCount >= count) {
                elements = inner + 0x20;
            }
        }
    }
    *outElements = elements;
    *outCount = count;
    return 1;
}

// name_eq (0x10002e0bc): строка лежит по [nameObj+0x10], читаем 24 байта.
static int PWNameIs(uint64_t nameObj, const char *name)
{
    if (!ESPLikePointer(nameObj)) { return 0; }
    uint64_t text = ESPRead64(nameObj + 0x10);
    if (!ESPLikePointer(text)) { return 0; }
    char buffer[24];
    memset(buffer, 0, sizeof(buffer));
    if (!ESPReadBulk(text, buffer, sizeof(buffer))) { return 0; }
    size_t length = strlen(name);
    if (length >= sizeof(buffer)) { return 0; }
    return memcmp(buffer, name, length) == 0 && buffer[length] == 0;
}

#pragma mark - Камера и VP

// Валидация итоговой VP-матрицы PASTAWARE (0x10002eccc).
static int PWMatValid(const float m[16])
{
    for (int i = 0; i < 16; i++) {
        if (!isfinite(m[i]) || fabsf(m[i]) > 100000.0f) { return 0; }
    }
    float columnX = fabsf(m[0]) + fabsf(m[4]) + fabsf(m[8]) + fabsf(m[12]);
    float columnW = fabsf(m[3]) + fabsf(m[7]) + fabsf(m[11]) + fabsf(m[15]);
    return (columnW > 0.05f && fminf(columnX, columnW) > 1e-4f) ? 1 : 0;
}

// getcamera (0x10002e914): сначала готовый кэш [cameraObject+0xF0],
// иначе result = first × transpose(second) из 0x80 байт по +0x70.
static int PWReadMatrix(uint64_t cameraObject, float out[16], int *source)
{
    float cached[16];
    if (ESPReadBulk(cameraObject + 0xF0, cached, sizeof(cached)) && PWMatValid(cached)) {
        memcpy(out, cached, sizeof(cached));
        if (source != NULL) { *source = 3; }
        return 1;
    }

    float raw[32];
    if (!ESPReadBulk(cameraObject + 0x70, raw, sizeof(raw))) { return 0; }
    const float *first = raw;
    const float *second = raw + 16;
    float combined[16];
    for (int row = 0; row < 4; row++) {
        for (int col = 0; col < 4; col++) {
            float sum = 0.0f;
            for (int j = 0; j < 4; j++) {
                sum += first[row + j] * second[col * 4 + j];
            }
            combined[col * 4 + row] = sum;
        }
    }
    if (!PWMatValid(combined)) { return 0; }
    memcpy(out, combined, sizeof(combined));
    if (source != NULL) { *source = 4; }
    return 1;
}

// build_players (0x100028a40): актор с именем «cpd» — это камера.
// Цепочка: [B+0xB6A3738] → +0xB8 → [obj] → getlist → вложенные списки →
// item: [item] = имя, [item+0x20] = актор; у актора [[actor+0x20]] должен
// совпадать с классом [B+0xB69A878].
static int PWResolveCamera(uint64_t base, uint64_t *outActor)
{
    uint64_t expectedClass = ESPRead64(base + kPWRvaCamera);
    if (!ESPLikePointer(expectedClass)) { gState.stage = 2; return 0; }

    uint64_t h1 = ESPRead64(base + kPWRvaWorldProbe);
    if (!ESPLikePointer(h1)) { gState.stage = 3; return 0; }
    uint64_t h2 = ESPRead64(h1 + 0xB8);
    if (!ESPLikePointer(h2)) { gState.stage = 4; return 0; }
    uint64_t root = ESPRead64(h2);
    if (!ESPLikePointer(root)) { gState.stage = 5; return 0; }

    uint64_t array1 = 0;
    uint32_t count1 = 0;
    if (!PWGetList(root, &array1, &count1)) { gState.stage = 6; return 0; }

    BOOL sawInner = NO, sawHolder = NO, sawActor = NO;
    for (uint32_t i = 0; i < count1; i++) {
        uint64_t e1 = ESPRead64(array1 + (uint64_t)i * 8);
        if (!ESPLikePointer(e1)) { continue; }
        uint64_t e2 = ESPRead64(e1 + 0x10);
        if (!ESPLikePointer(e2)) { continue; }
        uint64_t inner = ESPRead64(e2 + 0x18);
        uint64_t array2 = 0;
        uint32_t count2 = 0;
        if (!PWGetList(inner, &array2, &count2)) { continue; }
        sawInner = YES;

        for (uint32_t j = 0; j < count2; j++) {
            uint64_t entry = ESPRead64(array2 + (uint64_t)j * 8);
            if (!ESPLikePointer(entry)) { continue; }
            if (ESPRead8(entry + 0x20) != 0) { continue; }
            uint64_t holder = ESPRead64(entry + 0x10);
            uint64_t array3 = 0;
            uint32_t count3 = 0;
            if (!PWGetList(holder, &array3, &count3)) { continue; }
            sawHolder = YES;

            for (uint32_t k = 0; k < count3; k++) {
                uint64_t item = ESPRead64(array3 + (uint64_t)k * 8);
                if (!ESPLikePointer(item)) { continue; }
                uint64_t nameObj = ESPRead64(item);
                if (!ESPLikePointer(nameObj)) { continue; }
                uint64_t actor = ESPRead64(item + 0x20);
                if (!ESPLikePointer(actor)) { continue; }
                uint64_t child = ESPRead64(actor + 0x20);
                if (!ESPLikePointer(child) || ESPRead64(child) != expectedClass) { continue; }
                sawActor = YES;
                if (PWNameIs(nameObj, "cpd")) {
                    gState.stage = 0;
                    *outActor = actor;
                    return 1;
                }
            }
        }
    }
    gState.stage = sawActor ? 9 : (sawHolder ? 8 : (sawInner ? 7 : 6));
    return 0;
}

#pragma mark - Позиция игрока

static int ESPVecFinite1e5(const float *v)
{
    for (int i = 0; i < 3; i++) {
        if (!isfinite(v[i]) || fabsf(v[i]) > 1e5f) { return 0; }
    }
    return 1;
}

static int ESPQuatOk(const float *q)
{
    float sum = q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3];
    return (sum > 0.5f && sum < 1.5f) ? 1 : 0;
}

static int ESPScaleOk(const float *s)
{
    for (int i = 0; i < 3; i++) {
        if (!isfinite(s[i]) || fabsf(s[i]) > 100.0f) { return 0; }
    }
    return 1;
}

static void ESPRead48(uint64_t address, float out[12])
{
    uint8_t buffer[48];
    if (!ESPReadBulk(address, buffer, sizeof(buffer))) {
        memset(out, 0, 48);
        return;
    }
    memcpy(out, buffer, 48);
}

static int ESPPosValid(const float p[3])
{
    if (p[0] == 0.0f && p[1] == 0.0f && p[2] == 0.0f) { return 0; }
    for (int i = 0; i < 3; i++) {
        if (!isfinite(p[i])) { return 0; }
    }
    float m = fabsf(p[0]);
    if (fabsf(p[1]) > m) { m = fabsf(p[1]); }
    if (fabsf(p[2]) > m) { m = fabsf(p[2]); }
    return m <= 20000.0f ? 1 : 0;
}

// get_location / 0x10003e7cc: обход родителей трансформа, ≤50 шагов.
static int ESPPositionFromTransform(uint64_t transform, float out[3])
{
    uint64_t p = ESPRead64(transform + 0x10);
    if (!ESPLikePointer(p)) { return 0; }

    uint64_t ptrA = ESPRead64(p + 0x28);
    uint32_t index = ESPRead32(p + 0x30);
    if (!ESPLikePointer(ptrA)) { return 0; }

    uint64_t ptrB = ESPRead64(ptrA + 0x18);
    uint64_t ptrC = ESPRead64(ptrA + 0x20);
    if (!ESPLikePointer(ptrB) || !ESPLikePointer(ptrC)) { return 0; }

    float entry[12];
    ESPRead48(ptrB + (uint64_t)index * kOffNodeStride, entry);
    if (!ESPVecFinite1e5(entry) || !ESPQuatOk(entry + 3) || !ESPScaleOk(entry + 7)) { return 0; }

    float ax = entry[0], ay = entry[1], az = entry[2];
    uint32_t parent = ESPRead32(ptrC + (uint64_t)index * 4);

    for (int iter = 50; iter > 0 && (parent & 0x80000000u) == 0; iter--) {
        float e[12];
        ESPRead48(ptrB + (uint64_t)parent * kOffNodeStride, e);
        if (!ESPVecFinite1e5(e) || !ESPQuatOk(e + 3) || !ESPScaleOk(e + 7)) { return 0; }

        float px = e[0], py = e[1], pz = e[2];
        float qx = e[3], qy = e[4], qz = e[5], qw = e[6];
        float sx = e[7], sy = e[8], sz = e[9];
        float bx = ax * sx, by = ay * sy, bz = az * sz;

        float r00 = 1.0f - 2.0f * (qy * qy + qz * qz);
        float r01 = 2.0f * (qx * qy - qz * qw);
        float r02 = 2.0f * (qx * qz + qy * qw);
        float r10 = 2.0f * (qx * qy + qz * qw);
        float r11 = 1.0f - 2.0f * (qx * qx + qz * qz);
        float r12 = 2.0f * (qy * qz - qx * qw);
        float r20 = 2.0f * (qx * qz - qy * qw);
        float r21 = 2.0f * (qx * qw + qy * qz);
        float r22 = 1.0f - 2.0f * (qx * qx + qy * qy);

        ax = px + r00 * bx + r01 * by + r02 * bz;
        ay = py + r10 * bx + r11 * by + r12 * bz;
        az = pz + r20 * bx + r21 * by + r22 * bz;

        parent = ESPRead32(ptrC + (uint64_t)parent * 4);
    }

    out[0] = ax;
    out[1] = ay;
    out[2] = az;
    return 1;
}

// get_player_info: позиция из [entity+0x28], fallback [entity+0x30].
static int PWPositionForEntity(uint64_t entity, float out[3])
{
    uint64_t transform = ESPRead64(entity + 0x28);
    if (ESPLikePointer(transform) &&
        ESPPositionFromTransform(transform, out) && ESPPosValid(out)) { return 1; }
    transform = ESPRead64(entity + 0x30);
    if (ESPLikePointer(transform) &&
        ESPPositionFromTransform(transform, out) && ESPPosValid(out)) { return 1; }
    return 0;
}

#pragma mark - Список игроков

// 0x100029910. root = [base+0xB6B1808]; список по +0x40 или +0x50,
// дальше +0x30 → +0x18 → +0x10. Элемент массива — обёртка: сущность
// берём как [raw]. Отбор: u8@(entity+0x90) ∈ [1,32] и дедупликация.
static int PWBuildPlayerList(uint64_t base, uint64_t *outObjects, int capacity,
                             uint32_t *outEntries, uint32_t *outRejected)
{
    uint64_t root = ESPRead64(base + kPWRvaRoot);
    if (!ESPLikePointer(root)) { gState.stage = 10; return 0; }

    *outEntries = 0;
    *outRejected = 0;
    int bestCount = 0;
    int bestFlag = 0;

    for (int attempt = 0; attempt < 2; attempt++) {
        int flag = (attempt == 0) ? 0 : 1;
        uint64_t owner = ESPRead64(root + (flag ? 0x50 : 0x40));
        if (!ESPLikePointer(owner)) { continue; }
        uint64_t t2 = ESPRead64(owner + 0x30);
        if (!ESPLikePointer(t2)) { continue; }
        uint64_t t3 = ESPRead64(t2 + 0x18);
        if (!ESPLikePointer(t3)) { continue; }
        uint64_t items = ESPRead64(t3 + 0x10);
        if (!ESPLikePointer(items)) { continue; }
        uint32_t count = ESPRead32(t3 + 0x18);
        if (count < 1 || count > 0x1000u) { continue; }

        int countHere = 0;
        uint32_t rejectedHere = 0;
        uint64_t *tmp = (uint64_t *)malloc((size_t)count * sizeof(uint64_t));
        if (tmp == NULL) { continue; }

        for (uint32_t i = 0; i < count; i++) {
            uint64_t raw = ESPRead64(items + 0x20 + (uint64_t)i * 8);
            if (!ESPLikePointer(raw)) { rejectedHere++; continue; }
            uint64_t entity = ESPRead64(raw);
            if (!ESPLikePointer(entity)) { rejectedHere++; continue; }
            uint8_t slot = ESPRead8(entity + 0x90);
            if (slot < 1 || slot > 32) { rejectedHere++; continue; }

            int duplicate = 0;
            for (int j = 0; j < countHere; j++) {
                if (tmp[j] == entity) { duplicate = 1; break; }
            }
            if (duplicate) { continue; }
            tmp[countHere++] = entity;
        }

        if (countHere > bestCount) {
            bestCount = countHere;
            bestFlag = flag;
            *outEntries = count;
            *outRejected = rejectedHere;
            int copyCount = MIN(bestCount, capacity);
            memcpy(outObjects, tmp, (size_t)copyCount * sizeof(uint64_t));
        }
        free(tmp);
    }

    gState.root = root;
    gState.rootFlag = bestFlag;
    if (bestCount == 0) { gState.stage = 11; }
    return bestCount;
}

#pragma mark - Проекция

// w2s (0x10003eafc). column-major: m[col*4+row]. Возвращаем нормализованные
// 0..1 координаты иepth = w (расстояние вдоль взгляда камеры).
static int ESPWorldToScreen(const float m[16], const float pos[3],
                            CGPoint *outNormalized, float *outDepth)
{
    float w = m[3] * pos[0] + m[7] * pos[1] + m[11] * pos[2] + m[15];
    if (w < 1e-4f) { return 0; }
    float clipX = m[0] * pos[0] + m[4] * pos[1] + m[8]  * pos[2] + m[12];
    float clipY = m[1] * pos[0] + m[5] * pos[1] + m[9]  * pos[2] + m[13];
    outNormalized->x = 0.5f + 0.5f * (clipX / w);
    outNormalized->y = 0.5f - 0.5f * (clipY / w);
    if (outDepth != NULL) { *outDepth = w; }
    return 1;
}

#pragma mark - Основной проход

static void AscentESPTickOnce(void)
{
    static double sCachedEspSwitch = 0.0;
    static uint64_t sCachedSwitchUs = 0;
    uint64_t now = ESPNowUs();
    double espSwitch;
    if (sCachedSwitchUs != 0 && now - sCachedSwitchUs < 250000ull) {
        espSwitch = sCachedEspSwitch;
    } else {
        espSwitch = AscentSharedNumber(@"cheat.esp");
        sCachedEspSwitch = espSwitch;
        sCachedSwitchUs = now;
    }

    if (espSwitch <= 0.5) {
        memset(&gState, 0, sizeof(gState));
        AscentESPPublish(NULL, 0, NO, "esp выключен");
        return;
    }

    if (!AscentGameIsAttached()) {
        static uint64_t sLastAttachUs = 0;
        static int sAttaching = 0;
        if ((sLastAttachUs == 0 || now - sLastAttachUs >= 3000000ull) &&
            __sync_bool_compare_and_swap(&sAttaching, 0, 1)) {
            sLastAttachUs = now;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool { AscentGameProbe(@"standoff"); }
                __sync_lock_release(&sAttaching);
            });
        }
        AscentESPPublish(NULL, 0, NO, "нет доступа к процессу игры");
        return;
    }

    if (gState.base == 0) {
        gState.base = AscentGameImageBase(@"UnityFramework");
        if (gState.base == 0) {
            AscentESPPublish(NULL, 0, NO, "образ UnityFramework не найден");
            return;
        }
    }

    // Камера PASTAWARE: ищем один раз в секунду и сразу при провале VP.
    if (!ESPLikePointer(gState.cameraActor) ||
        now - gState.cameraAtUs >= 1000000ull || !gState.matrixReady) {
        uint64_t actor = 0;
        if (PWResolveCamera(gState.base, &actor) && ESPLikePointer(actor)) {
            gState.cameraActor = actor;
            gState.cameraAtUs = now;
        } else {
            gState.cameraActor = 0;
            gState.cameraObject = 0;
            gState.matrixReady = 0;
        }
    }

    if (ESPLikePointer(gState.cameraActor)) {
        uint64_t cameraObject = ESPRead64(gState.cameraActor + 0x10);
        if (ESPLikePointer(cameraObject)) {
            float matrix[16];
            int source = 0;
            if (PWReadMatrix(cameraObject, matrix, &source)) {
                gState.cameraObject = cameraObject;
                gState.matrixSource = source;
                memcpy(gState.matrix, matrix, sizeof(matrix));
                gState.matrixReady = 1;
            } else {
                gState.matrixReady = 0;
                gState.cameraActor = 0;   // следующий тик — полный поиск
            }
        } else {
            gState.matrixReady = 0;
            gState.cameraActor = 0;
        }
    }

    if (!gState.matrixReady) {
        char status[160];
        snprintf(status, sizeof(status),
                 "ESP PW: нет VP | stage=%d base=0x%llx",
                 gState.stage, gState.base);
        AscentESPPublish(NULL, 0, NO, status);
        if (now - gState.lastLogUs >= 3000000ull) {
            gState.lastLogUs = now;
            AscentHUDLog(@"[esp] PW камера не найдена/VP пуст: stage=%d base=0x%llx",
                         gState.stage, gState.base);
        }
        return;
    }

    uint64_t objects[kAscentESPMaxPlayers];
    memset(objects, 0, sizeof(objects));
    uint32_t entries = 0, rejected = 0;
    int count = PWBuildPlayerList(gState.base, objects, kAscentESPMaxPlayers,
                                  &entries, &rejected);
    gState.nEntries = entries;
    gState.nRejected = rejected;
    if (count <= 0) {
        char status[160];
        snprintf(status, sizeof(status),
                 "ESP PW: список пуст | stage=%d root=0x%llx",
                 gState.stage, gState.root);
        AscentESPPublish(NULL, 0, NO, status);
        return;
    }

    AscentESPPlayer players[kAscentESPMaxPlayers];
    memset(players, 0, sizeof(players));
    int playerCount = 0;

    for (int i = 0; i < count && playerCount < kAscentESPMaxPlayers; i++) {
        uint64_t entity = objects[i];
        float basePos[3];
        if (!PWPositionForEntity(entity, basePos)) { continue; }

        CGPoint baseScreen;
        float baseDepth = 0.0f;
        if (!ESPWorldToScreen(gState.matrix, basePos, &baseScreen, &baseDepth)) { continue; }
        if (baseDepth <= kPWDepthMin) { continue; }

        float headPos[3] = {basePos[0], basePos[1] + kPWHeadOffset, basePos[2]};
        CGPoint headScreen;
        float headDepth = 0.0f;
        if (!ESPWorldToScreen(gState.matrix, headPos, &headScreen, &headDepth)) { continue; }
        if (headDepth <= kPWDepthMin) { continue; }

        // 8 углов AABB PASTAWARE: x/z ±0.35, y = base или head.
        float cornersWorld[8][3];
        for (int c = 0; c < 8; c++) {
            cornersWorld[c][0] = basePos[0] + ((c & 1) ? kPWBoxHalf : -kPWBoxHalf);
            cornersWorld[c][1] = (c < 4) ? basePos[1] : headPos[1];
            cornersWorld[c][2] = basePos[2] + ((c & 2) ? kPWBoxHalf : -kPWBoxHalf);
        }

        CGPoint corners[8];
        BOOL allFront = YES;
        for (int c = 0; c < 8; c++) {
            float depth = 0.0f;
            if (!ESPWorldToScreen(gState.matrix, cornersWorld[c], &corners[c], &depth) ||
                depth <= 0.0f) {
                allFront = NO;
                break;
            }
        }
        if (!allFront) { continue; }

        AscentESPPlayer *player = &players[playerCount];
        memcpy(player->corners, corners, sizeof(corners));
        player->hasCorners = 1;
        player->screen = CGPointMake((baseScreen.x + headScreen.x) * 0.5f,
                                     (baseScreen.y + headScreen.y) * 0.5f);
        player->boxHeight = fabsf(baseScreen.y - headScreen.y);
        player->health = -1.0f;
        player->team = -1;
        player->distance = (int)(baseDepth + 0.5f);
        player->name[0] = 0;
        playerCount++;
    }

    gState.nPlayers = (uint32_t)playerCount;
    char status[192];
    snprintf(status, sizeof(status),
             "ESP PW: игроков %d (записей %u, отброшено %u, VP=%s)",
             playerCount, entries, rejected,
             gState.matrixSource == 3 ? "cache" : "view×proj");
    AscentESPPublish(players, playerCount, YES, status);

    if (now - gState.lastLogUs >= 5000000ull) {
        gState.lastLogUs = now;
        AscentHUDLog(@"[esp] PW root=0x%llx flag=%d cam=0x%llx VP=%d entries=%u reject=%u boxes=%d",
                     gState.root, gState.rootFlag, gState.cameraActor,
                     gState.matrixSource, entries, rejected, playerCount);
    }
}

#pragma mark - Таймер

static dispatch_queue_t gESPTickQueue = NULL;
static int gESPTickBusy = 0;

static void AscentESPStartTimer(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gESPTickQueue = dispatch_queue_create("com.ascentios.esp.tick", DISPATCH_QUEUE_SERIAL);
        dispatch_async(dispatch_get_main_queue(), ^{
            AscentHUDLog(@"[esp] PW box-цикл запущен");
            NSTimer *timer = [NSTimer timerWithTimeInterval:0.066
                                                     repeats:YES
                                                       block:^(NSTimer *fireTimer) {
                if (!__sync_bool_compare_and_swap(&gESPTickBusy, 0, 1)) { return; }
                dispatch_async(gESPTickQueue, ^{
                    @autoreleasepool { AscentESPTickOnce(); }
                    __sync_lock_release(&gESPTickBusy);
                });
            }];
            [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        });
    });
}

#pragma mark - Внешний интерфейс

void AscentESPSyncFromState(void)
{
    AscentESPStartTimer();
}

void AscentESPSetEnabled(BOOL enabled)
{
    if (enabled) { AscentESPStartTimer(); }
}

BOOL AscentESPIsEnabled(void)
{
    return AscentSharedNumber(@"cheat.esp") > 0.5;
}

void AscentESPRunProbe(void)
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            uint64_t base = gState.base ? gState.base : AscentGameImageBase(@"UnityFramework");
            AscentHUDLog(@"[esp] probe PW: attached=%d base=0x%llx",
                         AscentGameIsAttached(), base);
            if (base == 0 || !AscentGameIsAttached()) { return; }
            uint64_t actor = 0;
            BOOL camera = PWResolveCamera(base, &actor);
            AscentHUDLog(@"[esp] probe PW: camera=%d actor=0x%llx stage=%d",
                         camera, actor, gState.stage);
            uint64_t objects[kAscentESPMaxPlayers];
            uint32_t entries = 0, rejected = 0;
            int count = PWBuildPlayerList(base, objects, kAscentESPMaxPlayers,
                                          &entries, &rejected);
            AscentHUDLog(@"[esp] probe PW: actors=%d entries=%u rejected=%u",
                         count, entries, rejected);
        }
    });
}
