//
//  GameESP.mm
//  Ascent
//
//  Внешний ESP для Standoff 2. Отдельный процесс HUD читает память игры
//  через task_for_pid (GameMemory.mm) и раз в кадр публикует «снимок» —
//  готовый список игроков в нормализованных координатах экрана.
//  Рисовальщик (HUDOverlayView) только читает снимок: чтения памяти на
//  главном потоке нет.
//
//  РЕЗОЛВЕР. Список игроков, матрица камеры и позиции ищутся по цепочкам
//  указателей UnityFramework (статические поля, классы, массивы, TRS-записи
//  трансформов). Логика — построчный порт разобранного внешнего чита
//  (PastaWare): сканирование статиков (~200 мс), поиск «корня» и камеры
//  (~8 с), валидация класса игрока (K1), фильтр здоровья [1..32], цепочка
//  родителей трансформа (≤50 итераций), world→screen по 4x4 матрице.
//  Ручные смещения из plist для этого ESP не нужны.
//
#import "GameESP.h"
#import "GameMemory.h"
#import "HUDHelper.h"
#import <pthread.h>
#import <math.h>
#import <stdio.h>
#import <string.h>
#import <time.h>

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
    if (outInfo == NULL) {
        return 0;
    }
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

#pragma mark - Резолвер: константы UnityFramework

// Статические поля UnityFramework (RVA от базы образа).
static const uint64_t kRvaP1          = 0xB813600;  // аргумент фильтра списка игроков
static const uint64_t kRvaP2          = 0xB810E80;  // тег «корень P2»
static const uint64_t kRvaP3          = 0xB818340;  // тег «корень P3»
static const uint64_t kRvaP4          = 0xB802058;  // тег камеры
static const uint64_t kRvaK1          = 0xB8117D8;  // klass игроков
static const uint64_t kRvaRootProbe   = 0xB80FB2A0; // PlayerLoopHelper (Axiom)

// Прямые цепочки Axiom для Standoff 2 Remaster 1.0.0 (iOS arm64).
// Мир: [base+0xB800DB0] — Il2CppClass* UnityEngine.Awaitable;
//       [klass+0xB8] — static_fields; [static_fields+0x38] — объект мира.
// Камера: [base+0xA0CDEE0] → +0x58 → +0xB8 → [..] → +0x70 (объект камеры)
//         → +0xE8 → +0x20 (camHolder) → +0x10 (camChild) → +0x70 (view/proj).
static const uint64_t kRvaWorldProbe  = 0xB800DB0;  // Il2CppClass* Awaitable
static const uint64_t kRvaWorldClass  = 0xB80EF90;  // Il2CppClass* мира (yde/bwt)
static const uint64_t kRvaListClass   = 0xB7F98E0;  // Il2CppClass* List<T>
static const uint64_t kRvaCameraProbe = 0xA0CDEE0;  // статик UnityEngine.Camera
static const uint32_t kOffClassStaticFields = 0xB8; // Il2CppClass.static_fields
static const uint32_t kOffWorldStaticField  = 0x38; // world в static_fields
static const uint32_t kOffCamChain1   = 0x58;
static const uint32_t kOffCamChain2   = 0xB8;
static const uint32_t kOffCamObject   = 0x70;
static const uint32_t kOffCamObjectAlt = 0x68;
static const uint32_t kOffCamHolder1  = 0xE8;
static const uint32_t kOffCamHolder2  = 0x20;
static const uint32_t kOffCamChild    = 0x10;

// Точные RVA рабочего чита PASTAWARE. Это другая сборка Standoff 2: её
// UnityFramework лежит по другим адресам, и старые цепочки Ascent отсюда
// список игроков не находят. Корень игроков PASTAWARE — [base+0xB6B1808],
// остальные статики ниже используются камерой.
static const uint64_t kPWRvaRoot        = 0xB6B1808;
static const uint64_t kPWRvaRootB       = 0xB6ADA98;
static const uint64_t kPWRvaRootC       = 0xB6AC988;
static const uint64_t kPWRvaCamera      = 0xB69A878;
static const uint64_t kPWRvaWorldProbe  = 0xB6A3738;
// Статики классов: [B+0xB6AE960] и [B+0xB6AE9D8] — оба встречаются в
// проверках игрока/флага списка PASTAWARE.
static const uint64_t kPWRvaPlayerKlass = 0xB6AE960;
static const uint64_t kPWRvaPlayerKlass2 = 0xB6AE9D8;

// 11 пар «кандидат klass → смещение поля» для поиска корня.
static const uint64_t kCandidateRva[11] = {
    0xB816578, 0xB8142F8, 0xB818CD8, 0xB811560, 0xB813C90, 0xB8130D8,
    0xB814E60, 0xB811020, 0xB816CD0, 0xB812F18, 0xB817EF0
};
static const uint32_t kCandidateFieldOff[11] = {16, 16, 16, 16, 16, 64, 56, 32, 40, 16, 16};

// Смещения полей игрока (из f_2840c / f_27ed0).
static const uint32_t kOffTeam       = 0x14;  // u8 команда
static const uint32_t kOffComponents = 0x28;  // u64 держатель компонентов
static const uint32_t kOffHealth     = 0x90;  // u8 здоровье (фильтр 1..32)

// Держатель трансформа игрока (f_2840c): [obj+0x70] → [+0x10] → трансформ.
static const uint32_t kOffPlayerHolder = 0x70;

// Камера и компоненты (из f_282ac / f_2b854 / f_3c2ec).
static const uint32_t kOffCamView   = 0x70;  // view: 64 байта
static const uint32_t kOffCamProj   = 0xB0;  // proj: 64 байта
static const uint32_t kOffCamCached = 0xF0;  // готовая матрица proj×view (кэш)
static const uint32_t kOffNodeStride = 0x30; // размер TRS-записи
static const uint32_t kMaxComponents = 64;   // count компонентов ∈ [1,64]

// Тайминги (мкс), как в оригинале.
static const uint64_t kScanIntervalUs   = 200ull * 1000ull;    // перескан статиков
static const uint64_t kRootsIntervalUs  = 8000ull * 1000ull;   // полный поиск корня/камеры
static const uint64_t kRootsRetryUs     = 3125ull * 1000ull;   // повтор, если корня нет

#pragma mark - Резолвер: состояние

typedef struct {
    uint64_t base;        // база UnityFramework
    uint64_t P1, P2, P3, P4, K1;

    uint64_t rootA;       // «корень» списка игроков
    int      rootFlag;    // 0 → список по rootA+0x40, 1 → rootA+0x50

    uint64_t camHolder;   // объект камеры (из поиска корня)
    uint64_t camObj;      // камера, с которой перечитываем матрицу
    uint64_t pwCamera;    // найденный финальный игрок PASTAWARE (кэш)
    uint64_t pwCameraAtUs;
    int      matrixReady;
    float    matrix[16];
    int      matrixSource;  // 1 = кэш cam+0xF0, 2 = proj × view

    uint64_t lastScanUs;
    uint64_t lastRootsUs;
    uint64_t lastLogUs;

    // диагностика (видна в Misc)
    int      lastFail;      // код неудачи поиска корня (0 — ок)
    int      pwMode;        // 1 — корень/камера найдены по цепочке PASTAWARE
    int      listVariant;   // 1 или 2 — какая вложенность списка сработала
    uint32_t nEntries;      // сколько записей в списке
    uint32_t nRejected;     // отброшено (не K1 / здоровье вне 1..32)
    uint32_t nPlayers;      // сколько игроков в последнем снимке
} ESPResolver;

static ESPResolver gResolver;

static uint64_t ESPNowUs(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ull + (uint64_t)ts.tv_nsec / 1000ull;
}

#pragma mark - Резолвер: чтение

// Диапазон адресов, который читает оригинал (guard «addr ∈ [1; ~100 ГБ]»).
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

// Читает массив как readarray_2aee8: count = u32@(obj+0x18) ∈ [1,0x2000];
// элементы — obj+0x20, если u64@(obj+0x20) похож на выровненный указатель;
// иначе inner = u64@(obj+0x10): если count2 = u32@(inner+0x18) < 0x2001 и
// count2 ≥ count — элементы в inner+0x20, иначе снова obj+0x20.
static BOOL ESPReadArrayInfo(uint64_t obj, uint64_t *outElements, uint32_t *outCount)
{
    *outElements = 0;
    *outCount = 0;
    if (!ESPLikePointer(obj)) { return NO; }
    uint32_t count = ESPRead32(obj + 0x18);
    if (count < 1 || count > 0x2000) { return NO; }

    uint64_t elements = obj + 0x20;
    uint64_t first = ESPRead64(obj + 0x20);
    if (!(ESPLikePointer(first) && (first & 7) == 0)) {
        uint64_t inner = ESPRead64(obj + 0x10);
        if (inner >= 0x1000001ull) {
            uint32_t count2 = ESPRead32(inner + 0x18);
            if (count2 < 0x2001 && count2 >= count) {
                elements = inner + 0x20;
            }
        }
    }
    *outElements = elements;
    *outCount = count;
    return YES;
}

#pragma mark - Резолвер: матрица

// Валидация 4x4 матрицы (как validate из оригинала): все значения конечны и
// |v| ≤ 1e5; частичная сумма третьей строки > 0.05; суммы строк 0 и 3 > 1e-4.
static int ESPMatValid(const void *matrix64)
{
    const float *m = (const float *)matrix64;
    for (int i = 0; i < 16; i++) {
        if (!isfinite(m[i]) || fabsf(m[i]) > 1e5f) { return 0; }
    }
    float partial3 = fabsf(m[3]) + fabsf(m[7]) + fabsf(m[11]);
    if (!(partial3 > 0.05f)) { return 0; }
    float sum0 = fabsf(m[0]) + fabsf(m[4]) + fabsf(m[8]) + fabsf(m[12]);
    float sum3 = partial3 + fabsf(m[15]);
    return (sum0 > 1e-4f && sum3 > 1e-4f) ? 1 : 0;
}

// C = A × B (по строкам, как в оригинальном fallback).
static void ESPMatMul(float out[16], const float a[16], const float b[16])
{
    for (int r = 0; r < 4; r++) {
        for (int c = 0; c < 4; c++) {
            out[c * 4 + r] = a[r]        * b[c * 4]
                           + a[4 + r]    * b[c * 4 + 1]
                           + a[8 + r]    * b[c * 4 + 2]
                           + a[12 + r]   * b[c * 4 + 3];
        }
    }
}

// Валидация view (f_2b350): все элементы конечны и |v| ≤ 1e5; m33 ∈ [0.9,1.1];
// нормы первых трёх строк 3x3: |row0|² ≤ 4 и min(|row0|²,|row1|²) ≥ 0.25,
// |row2|² ∈ [0.25,4].
static int ESPViewValid(const float *v)
{
    for (int i = 0; i < 16; i++) {
        if (!isfinite(v[i]) || fabsf(v[i]) > 1e5f) { return 0; }
    }
    if (!(v[15] >= 0.9f && v[15] <= 1.1f)) { return 0; }
    float row0 = v[0] * v[0] + v[4] * v[4] + v[8] * v[8];
    float row1 = v[1] * v[1] + v[5] * v[5] + v[9] * v[9];
    float row2 = v[2] * v[2] + v[6] * v[6] + v[10] * v[10];
    if (!(row0 <= 4.0f)) { return 0; }
    if (!(fminf(row0, row1) >= 0.25f)) { return 0; }
    if (!(row2 >= 0.25f && row2 <= 4.0f)) { return 0; }
    return 1;
}

// Валидация проекции (f_2b350): все элементы конечны и |v| ≤ 1e5; m00 ∈ [0.1,10].
static int ESPProjValid(const float *p)
{
    for (int i = 0; i < 16; i++) {
        if (!isfinite(p[i]) || fabsf(p[i]) > 1e5f) { return 0; }
    }
    if (!(p[0] >= 0.1f && p[0] <= 10.0f)) { return 0; }
    return 1;
}

// Сырые две матрицы камеры-ребёнка (f_2b350): 128 байт по camChild+0x70.
// Не навязываем роли view/proj: Axiom просто читает первую и вторую половины.
static int ESPRawMatrices(uint64_t camChild, float first[16], float second[16])
{
    uint8_t raw[128];
    if (!ESPReadBulk(camChild + kOffCamView, raw, sizeof(raw))) { return 0; }
    memcpy(first, raw, 64);
    memcpy(second, raw + 64, 64);
    return 1;
}

// Совместимость со старым сканом: считаем, что первая половина — view,
// вторая — proj, и проверяем их профильными валидаторами.
static int ESPRawViewProj(uint64_t camChild, float view[16], float proj[16])
{
    if (!ESPRawMatrices(camChild, view, proj)) { return 0; }
    return ESPViewValid(view) && ESPProjValid(proj);
}

// Комбинированная матрица (f_2b218). Axiom читает 0x80 байт по camChild+0x70
// и считает C = first × second в row-major. В column-major это second × first;
// именно так и умножаем, не полагаясь на то, какая половина — view, а какая proj.
// Кэш camChild+0xF0 — только запасной путь.
static int ESPCombinedMatrix(uint64_t camChild, float out[16], int *source)
{
    float first[16], second[16];
    if (ESPRawMatrices(camChild, first, second)) {
        ESPMatMul(out, second, first);
        if (ESPMatValid(out)) {
            if (source != NULL) { *source = 2; }
            return 1;
        }
    }
    uint8_t fast[64];
    if (ESPReadBulk(camChild + kOffCamCached, fast, sizeof(fast)) && ESPMatValid(fast)) {
        memcpy(out, fast, 64);
        if (source != NULL) { *source = 1; }
        return 1;
    }
    return 0;
}

// Обновление матрицы (f_282ac): camChild = u64@(camHolder+0x10) — обязательный
// хоп; свежий путь — гейт сырых view/proj и комбинированная матрица; иначе
// кэш прошлой камеры; при провале — сброс готовности.
// PASTAWARE: точный getlist (0x10002dffc). Проверка из дизассемблера —
// `w0 >= 1` (cmn w8,#0x2000), а НЕ «только 1 или 2». Внутренний список
// дополнительно ограничен 0x2000. Верхняя граница здесь добавлена только
// как защита от мусорного счётчика, реальные списки намного меньше.
static int PWGetList(uint64_t obj, uint64_t *outElements, uint32_t *outCount)
{
    *outElements = 0;
    *outCount = 0;
    if (obj < 0x01000000ull) { return 0; }
    uint32_t count = ESPRead32(obj + 0x18);
    if (count < 1 || count > 0x2000u) { return 0; }

    uint64_t elements = obj + 0x20;
    uint64_t direct = ESPRead64(obj + 0x20);
    if (direct >= 0x01000000ull && (direct & 7) == 0) {
        elements = direct;
    } else {
        uint64_t inner = ESPRead64(obj + 0x10);
        if (inner >= 0x01000001ull) {
            uint32_t innerCount = ESPRead32(inner + 0x18);
            if (innerCount < 0x2001u && (int32_t)innerCount >= (int32_t)count) {
                elements = inner + 0x20;
            }
        }
    }
    *outElements = elements;
    *outCount = count;
    return 1;
}

// PASTAWARE: name_eq (0x10002e0bc). Имя лежит по [obj+0x10], читается ровно
// 24 байта и сравнивается полностью до NUL.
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

// PASTAWARE: поиск «камеры» — финального актора из build_players
// (0x100028a40). Он же сохраняется в гэйтовом глобале 0x1000b900 и несёт
// view/proj по +0xF0 / +0x70. Старые цепочки Ascent здесь не работают.
// Код stages нужен только для диагностики: по нему видно, где оборвалась цепочка.
static uint32_t sPWCameraStage = 0;
static uint64_t PWResolveCameraObject(void)
{
    ESPResolver *r = &gResolver;
    if (!r->pwMode) { sPWCameraStage = 1; return 0; }

    uint64_t expectedClass = ESPRead64(r->base + kPWRvaCamera);
    if (!ESPLikePointer(expectedClass)) { sPWCameraStage = 2; return 0; }

    // В этой цепочке h1/h2 и e1/e2/entry/item — «малые» 24-битные хендлы;
    // настоящими указателями являются только obj, holder и inner.
    uint64_t h1 = ESPRead64(r->base + kPWRvaWorldProbe);
    if ((h1 >> 24) != 0) { sPWCameraStage = 3; return 0; }
    uint64_t h2 = ESPRead64(h1 + 0xB8);
    if ((h2 >> 24) != 0) { sPWCameraStage = 4; return 0; }
    uint64_t root = ESPRead64(h2);
    uint64_t array1 = 0;
    uint32_t count1 = 0;
    if (!PWGetList(root, &array1, &count1)) { sPWCameraStage = 5; return 0; }

    uint64_t fallback = 0;
    BOOL sawInner = NO;
    BOOL sawHolder = NO;
    BOOL sawActor = NO;
    for (uint32_t i = 0; i < count1; i++) {
        uint64_t e1 = ESPRead64(array1 + (uint64_t)i * 8);
        if ((e1 >> 24) != 0) { continue; }
        uint64_t e2 = ESPRead64(e1 + 0x10);
        if ((e2 >> 24) != 0) { continue; }
        uint64_t inner = ESPRead64(e2 + 0x18);
        uint64_t array2 = 0;
        uint32_t count2 = 0;
        if (!PWGetList(inner, &array2, &count2)) { continue; }
        sawInner = YES;

        for (uint32_t j = 0; j < count2; j++) {
            uint64_t entry = ESPRead64(array2 + (uint64_t)j * 8);
            if ((entry >> 24) != 0) { continue; }
            if (ESPRead8(entry + 0x20) != 0) { continue; }
            uint64_t holder = ESPRead64(entry + 0x10);
            uint64_t array3 = 0;
            uint32_t count3 = 0;
            if (!PWGetList(holder, &array3, &count3)) { continue; }
            sawHolder = YES;

            for (uint32_t k = 0; k < count3; k++) {
                uint64_t item = ESPRead64(array3 + (uint64_t)k * 8);
                if ((item >> 24) != 0) { continue; }
                uint64_t nameObj = ESPRead64(item);
                uint64_t actor = ESPRead64(item + 0x20);
                if (!ESPLikePointer(actor) || ESPRead64(actor) != expectedClass) { continue; }
                sawActor = YES;
                if (PWNameIs(nameObj, "cpd")) { sPWCameraStage = 0; return actor; }
                if (PWNameIs(nameObj, "src")) { continue; }
                if (fallback == 0) { fallback = actor; }
            }
        }
    }
    if (fallback != 0) { sPWCameraStage = 0; return fallback; }
    sPWCameraStage = sawActor ? 8 : (sawHolder ? 7 : (sawInner ? 6 : 5));
    return 0;
}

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

// Чтение VP (0x10002e914): сначала готовый кэш [camera+0xF0], иначе
// transpose(first) × transpose(second) из 0x80 байт по [camera+0x70].
static int PWReadMatrix(uint64_t camera, float out[16], int *source)
{
    float cached[16];
    if (ESPReadBulk(camera + 0xF0, cached, sizeof(cached)) && PWMatValid(cached)) {
        memcpy(out, cached, sizeof(cached));
        if (source != NULL) { *source = 3; }
        return 1;
    }

    float raw[32];
    if (!ESPReadBulk(camera + 0x70, raw, sizeof(raw))) { return 0; }
    const float *first = raw;
    const float *second = raw + 16;
    float combined[16];
    // Дословно как 0x10002e9b0: A[row+j] * B[col*4+j], результат в
    // result[col*4+row] (column-major для w2s).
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

static int ESPUpdateMatrix(void)
{
    ESPResolver *r = &gResolver;
    uint64_t now = ESPNowUs();

    // PASTAWARE: камера — актор из рабочего списка, матрица читается из его
    // собственного трансформа. Полный обход вложенных списков стоит дорого,
    // поэтому повторяем его раз в секунду (и сразу при провале матрицы), а не
    // на каждом кадре — это и нагрузка, и лишние обращения к памяти игры.
    if (r->pwMode) {
        uint64_t camera = r->pwCamera;
        if (!ESPLikePointer(camera) || now - r->pwCameraAtUs >= 1000000ull) {
            camera = PWResolveCameraObject();
            r->pwCamera = ESPLikePointer(camera) ? camera : 0;
            r->pwCameraAtUs = now;
        }
        // 0x100029ecc: г_Player → obj = rd64(g_Player+0x10); именно obj
        // несёт [obj+0xF0] и [obj+0x70].
        uint64_t cameraObject = ESPRead64(camera + 0x10);
        if (ESPLikePointer(camera) && ESPLikePointer(cameraObject)) {
            float out[16];
            int source = 0;
            if (PWReadMatrix(cameraObject, out, &source)) {
                static int sLoggedPWCamera = 0;
                if (!sLoggedPWCamera) {
                    sLoggedPWCamera = 1;
                    AscentHUDLog(@"[esp] PW camera=0x%llx obj=0x%llx matrixSource=%d",
                                 camera, cameraObject, source);
                }
                r->camHolder = camera;
                r->camObj = cameraObject;
                r->matrixSource = source;
                memcpy(r->matrix, out, sizeof(out));
                r->matrixReady = 1;
                return 1;
            }
        }
        // Матрица не прочиталась — следующий тик должен заново найти камеру.
        r->pwCamera = 0;
        r->pwCameraAtUs = 0;
        static uint64_t sLastCameraFailLog = 0;
        if (now - sLastCameraFailLog >= 3000000ull) {
            sLastCameraFailLog = now;
            AscentHUDLog(@"[esp] PW камера не найдена: stage=%u base=0x%llx cam=0x%llx",
                         sPWCameraStage, r->base, camera);
        }
    }

    uint64_t camChild = ESPRead64(r->camHolder + 0x10);
    if (ESPLikePointer(camChild)) {
        float out[16];
        int source = 0;
        if (ESPCombinedMatrix(camChild, out, &source)) {
            r->camObj = camChild;
            r->matrixSource = source;
            memcpy(r->matrix, out, 64);
            r->matrixReady = 1;
            return 1;
        }
    }

    if (r->matrixReady && ESPLikePointer(r->camObj)) {
        float out[16];
        if (ESPCombinedMatrix(r->camObj, out, NULL)) {
            memcpy(r->matrix, out, 64);
            return 1;
        }
        r->matrixReady = 0;
        r->camObj = 0;
    }
    return 0;
}

static int ESPClassNameIs(uint64_t klass, const char *name);

// Прямой мир Axiom: [base+0xB800DB0] → +0xB8 (static_fields) → +0x38.
// Класс мира — «yde» (список по +0x40) или «bwt» (по +0x50).
static uint64_t ESPResolveWorldDirect(int *outFlag)
{
    ESPResolver *r = &gResolver;
    if (!ESPLikePointer(r->base)) { return 0; }

    uint64_t klass = ESPRead64(r->base + kRvaWorldProbe);
    if (!ESPLikePointer(klass)) { return 0; }
    uint64_t statics = ESPRead64(klass + kOffClassStaticFields);
    if (!ESPLikePointer(statics)) { return 0; }
    uint64_t world = ESPRead64(statics + kOffWorldStaticField);
    if (!ESPLikePointer(world)) { return 0; }

    uint64_t worldClass = ESPRead64(world);
    if (!ESPLikePointer(worldClass)) { return 0; }

    // Axiom дополнительно сверяет [world] с классом из 0xB80EF90. Если статик
    // не прочитался, доверяем точному имени класса.
    uint64_t expected = ESPRead64(r->base + kRvaWorldClass);
    if (ESPLikePointer(expected) && expected != worldClass) { return 0; }

    if (ESPClassNameIs(worldClass, "yde")) {
        if (outFlag != NULL) { *outFlag = 0; }
        return world;
    }
    if (ESPClassNameIs(worldClass, "bwt")) {
        if (outFlag != NULL) { *outFlag = 1; }
        return world;
    }
    return 0;
}

// Прямая камера Axiom:
//   p0=[base+0xA0CDEE0] → p1=[p0+0x58] → p2=[p1+0xB8] → p3=[p2]
//   cameraObject=[p3+0x70] (запасной +0x68) → holder=[..+0xE8]
//   camHolder=[holder+0x20]; у camHolder+0x10 лежит camChild с view/proj.
static uint64_t ESPResolveCameraDirect(void)
{
    ESPResolver *r = &gResolver;
    if (!ESPLikePointer(r->base)) { return 0; }

    uint64_t p0 = ESPRead64(r->base + kRvaCameraProbe);
    if (!ESPLikePointer(p0)) { return 0; }
    uint64_t p1 = ESPRead64(p0 + kOffCamChain1);
    if (!ESPLikePointer(p1)) { return 0; }
    uint64_t p2 = ESPRead64(p1 + kOffCamChain2);
    if (!ESPLikePointer(p2)) { return 0; }
    uint64_t p3 = ESPRead64(p2);
    if (!ESPLikePointer(p3)) { return 0; }

    uint64_t cameraObject = ESPRead64(p3 + kOffCamObject);
    if (!ESPLikePointer(cameraObject)) {
        cameraObject = ESPRead64(p3 + kOffCamObjectAlt);
    }
    if (!ESPLikePointer(cameraObject)) { return 0; }

    uint64_t holder = ESPRead64(cameraObject + kOffCamHolder1);
    if (!ESPLikePointer(holder)) { return 0; }
    uint64_t camHolder = ESPRead64(holder + kOffCamHolder2);
    if (!ESPLikePointer(camHolder)) { return 0; }

    uint64_t camChild = ESPRead64(camHolder + kOffCamChild);
    if (!ESPLikePointer(camChild)) { return 0; }
    float first[16], second[16], combined[16];
    if (!ESPRawMatrices(camChild, first, second)) { return 0; }
    ESPMatMul(combined, second, first);
    if (!ESPMatValid(combined)) { return 0; }
    return camHolder;
}

// Мягкая проверка цепочки игроков: все указатели на месте; количество может
// быть 0 (меню/лобби), поэтому count здесь не требуем.
static int ESPWorldChainLooksValid(uint64_t world, uint32_t flag)
{
    uint64_t t1 = ESPRead64(world + (flag ? 0x50 : 0x40));
    if (!ESPLikePointer(t1)) { return 0; }
    uint64_t t2 = ESPRead64(t1 + 0x30);
    if (!ESPLikePointer(t2)) { return 0; }
    uint64_t t3 = ESPRead64(t2 + 0x18);
    if (!ESPLikePointer(t3)) { return 0; }
    uint64_t array = ESPRead64(t3 + 0x10);
    if (!ESPLikePointer(array)) { return 0; }
    return 1;
}

#pragma mark - Резолвер: скан статиков и поиск корня

static void ESPScanStatics(uint64_t base)
{
    ESPResolver *r = &gResolver;
    r->P1 = ESPRead64(base + kRvaP1);
    r->P2 = ESPRead64(base + kRvaP2);
    r->P3 = ESPRead64(base + kRvaP3);
    r->P4 = ESPRead64(base + kRvaP4);
    r->K1 = ESPRead64(base + kRvaK1);
}

// Имя класса (strcompare_2afa8): u64@(klass+0x10) — сырая C-строка; читаем
// 32 байта и сравниваем точное имя с завершающим нулём. Так короткие имена
// (yde/bwt/jug/chh) не зависят от мусора после строки.
static int ESPClassNameIs(uint64_t klass, const char *name)
{
    if (!ESPLikePointer(klass) || name == NULL) { return 0; }
    uint64_t namePtr = ESPRead64(klass + 0x10);
    if (!ESPLikePointer(namePtr)) { return 0; }
    uint8_t buffer[32];
    memset(buffer, 0, sizeof(buffer));
    if (!ESPReadBulk(namePtr, buffer, sizeof(buffer))) { return 0; }
    size_t length = strlen(name);
    if (length == 0 || length >= sizeof(buffer)) { return 0; }
    return memcmp(buffer, name, length) == 0 ? 1 : 0;
}

// Копия имени класса в буфер — только для диагностических строк журнала.
static void ESPClassNameCopy(uint64_t object, char *out, size_t cap)
{
    if (out == NULL || cap == 0) { return; }
    out[0] = '\0';
    uint64_t klass = ESPRead64(object);
    if (!ESPLikePointer(klass)) { return; }
    uint64_t namePtr = ESPRead64(klass + 0x10);
    if (!ESPLikePointer(namePtr)) { return; }
    char buffer[48];
    memset(buffer, 0, sizeof(buffer));
    if (!ESPReadBulk(namePtr, buffer, sizeof(buffer) - 1)) { return; }
    strncpy(out, buffer, cap - 1);
    out[cap - 1] = '\0';
}

// check_27674 (реализация ниже, нужна и поиску корня).
static int ESPCheckRoot(uint64_t root);

// Цепочка списка игроков от ПРОИЗВОЛЬНОГО корня с заданным флагом:
//   [root + (флаг?0x50:0x40)] → [..+0x30] → [..+0x18] → [..+0x10];
// годна, если счётчики правдоподобны (как validate_275a4) и count ∈ [1,0x800].
// Нужна, когда теги корня (P2/P3) не прочитались: находим корень по тому,
// что от него реально строится список игроков.
static int ESPListCountForRoot(uint64_t root, uint32_t flag, uint32_t *outCount)
{
    uint64_t t1 = ESPRead64(root + (flag ? 0x50 : 0x40));
    if (!ESPLikePointer(t1)) { return 0; }
    uint64_t t2 = ESPRead64(t1 + 0x30);
    if (!ESPLikePointer(t2)) { return 0; }
    uint64_t t3 = ESPRead64(t2 + 0x18);
    if (!ESPLikePointer(t3)) { return 0; }
    uint64_t t4 = ESPRead64(t3 + 0x10);
    if (!ESPLikePointer(t4)) { return 0; }

    uint32_t countA = ESPRead32(t3 + 0x18);
    uint32_t countB = ESPRead32(t4 + 0x18);
    if (countA < 1 || countA > 0x800) { return 0; }
    if (countA <= countB) {
        uint32_t merged = (countA - 1u) | (countB - 1u);
        if (merged >= 0x2000u) { return 0; }
    }
    if (outCount != NULL) { *outCount = countA; }
    return 1;
}

// PASTAWARE: корень списка игроков лежит в статике [base+0xB6B1808].
// Флаг (+0x40 или +0x50) в readonly-памяти чита хранится в его собственном
// глобале, которого у нас нет, поэтому определяем его по содержимому цепочки.
static int PWFinderRoot(uint64_t base, uint64_t *outRoot, int *outFlag)
{
    uint64_t root = ESPRead64(base + kPWRvaRoot);
    if (!ESPLikePointer(root)) { return 0; }

    // check_0x1000290b4: флаг +0x40, если первый указатель списка совпадает
    // с одним из статик-классов, иначе +0x50. Используем это как подсказку,
    // но всё равно проверяем, что по выбранному флагу строится список.
    uint64_t first = ESPRead64(root);
    uint64_t k1 = ESPRead64(base + kPWRvaRootC);
    uint64_t k2 = ESPRead64(base + kPWRvaPlayerKlass);
    int preferred = 1;
    if ((ESPLikePointer(k1) && first == k1) ||
        (ESPLikePointer(k2) && first == k2)) { preferred = 0; }

    for (int attempt = 0; attempt < 2; attempt++) {
        int flag = attempt == 0 ? preferred : 1 - preferred;
        uint32_t count = 0;
        if (ESPListCountForRoot(root, (uint32_t)flag, &count)) {
            *outRoot = root;
            *outFlag = flag;
            return 1;
        }
    }
    return 0;
}

// Поиск «корня» списка игроков и камеры (порт f_270f0):
//   v1=[base+0xB80B2A0] → v2=[v1+0xB8] → v3=[v2] → массив1;
//   elem1 → z1=[elem1+0x10] → z2=[z1+0x18] → массив2;
//   elem2: u8@(elem2+0x20)==0 → u64@(elem2+0x10) → массив3;
//   elem3: klass=[elem3]; до 10 кандидатов (первый матч выигрывает, без break),
//   w=[v] == P3 → корень (флаг 0), w == P2 → запасной (флаг 1). Камера:
//   a2=[elem3+0x20] при [a2]==P4: имя «loa» → камера безусловно, «qst» —
//   пропуск, иначе — только если камеры ещё нет. Старые корень/камеру при
//   неудаче не затираем.
static void ESPFindRoots(void)
{
    ESPResolver *r = &gResolver;
    r->lastFail = 0;

    // 0) PASTAWARE: точный статик корня игроков. Это приоритетный путь —
    //    старые цепочки Remaster на этой сборке игры список не находят.
    uint64_t pwRoot = 0;
    int pwFlag = -1;
    if (PWFinderRoot(r->base, &pwRoot, &pwFlag)) {
        if (pwRoot != r->rootA || r->rootFlag != pwFlag || !r->pwMode) {
            r->rootA = pwRoot;
            r->rootFlag = pwFlag;
            r->pwMode = 1;
            r->camObj = 0;
            r->pwCamera = 0;
            r->pwCameraAtUs = 0;
            r->matrixReady = 0;
        }
        r->lastFail = 0;
        // Дальнейший скан использует теги другой сборки и может подменить
        // найденный корень чужим объектом. Камера PASTAWARE резолвится
        // отдельно в ESPUpdateMatrix.
        return;
    } else {
        // Статик корня может на кадр пропасть (в лобби/загрузке). Не пускаем
        // старый скан перезаписывать уже найденный PW-корень.
        if (!ESPLikePointer(ESPRead64(r->base + kPWRvaRoot))) {
            r->pwMode = 0;
            r->pwCamera = 0;
            r->pwCameraAtUs = 0;
        } else {
            return;
        }
    }

    // 1) Прямые цепочки Axiom (Remaster 1.0.0). Камеру обновляем всегда,
    //    мир — только если его цепочка игроков выглядит живой. Это основной
    //    путь; старый VContainer-скан ниже остаётся запасным.
    uint64_t directCamera = ESPResolveCameraDirect();
    if (ESPLikePointer(directCamera) && directCamera != r->camHolder) {
        r->camHolder = directCamera;
        r->camObj = 0;
        r->matrixReady = 0;
    }

    int directFlag = -1;
    uint64_t directWorld = ESPResolveWorldDirect(&directFlag);
    if (ESPLikePointer(directWorld) && directFlag >= 0 &&
        ESPWorldChainLooksValid(directWorld, (uint32_t)directFlag)) {
        if (directWorld != r->rootA || r->rootFlag != directFlag) {
            r->rootA = directWorld;
            r->rootFlag = directFlag;
            r->camObj = 0;
            r->matrixReady = 0;
        }
        static uint64_t sLastDirectLogUs = 0;
        uint64_t directLogNow = ESPNowUs();
        if (sLastDirectLogUs == 0 || directLogNow - sLastDirectLogUs >= 5000000ull) {
            sLastDirectLogUs = directLogNow;
            AscentHUDLog(@"[esp] direct: world=0x%llx flag=%d cam=0x%llx",
                         directWorld, directFlag, r->camHolder);
        }
        r->lastFail = 0;
        return;
    }

    // Теги корня (P3/P2) могут не прочитаться на другой версии игры — тогда
    // работаем «по содержимому»: ищем любой узел, у которого цепочка списка
    // игроков даёт правдоподобное число записей.
    const BOOL haveTags = ESPLikePointer(r->P3) || ESPLikePointer(r->P2);

    uint64_t candidates[10];
    for (int c = 0; c < 10; c++) {
        candidates[c] = ESPRead64(r->base + kCandidateRva[c]);
    }

    uint64_t v1 = ESPRead64(r->base + kRvaRootProbe);
    if (!ESPLikePointer(v1)) { r->lastFail = 2; return; }
    uint64_t v2 = ESPRead64(v1 + 0xB8);
    if (!ESPLikePointer(v2)) { r->lastFail = 2; return; }
    uint64_t v3 = ESPRead64(v2);
    if (!ESPLikePointer(v3)) { r->lastFail = 3; return; }

    uint64_t elements1 = 0;
    uint32_t count1 = 0;
    if (!ESPReadArrayInfo(v3, &elements1, &count1)) { r->lastFail = 3; return; }

    // Поля-кандидаты, по которым у узла лежит ссылка на корень. В оригинале
    // смещение берётся из таблицы вместе с адресом класса; здесь мы эту
    // таблицу дублируем, но дополнительно перебираем ВСЕ типовые смещения —
    // так поиск переживает смену таблицы при обновлении игры.
    static const uint32_t kFieldSweep[] = {
        0x10, 0x18, 0x20, 0x28, 0x30, 0x38, 0x40, 0x48, 0x50, 0x58, 0x60
    };
    static const int kFieldSweepCount = (int)(sizeof(kFieldSweep) / sizeof(kFieldSweep[0]));

    uint64_t foundRoot = 0;
    uint64_t fallbackRoot = 0;
    uint64_t validatedRoot[2] = { 0, 0 };
    uint64_t camExact = 0;      // камера по точному признаку оригинала ([a2] == P4)
    uint64_t camContent = 0;    // запасная: у ребёнка валидные view/proj

    // Бюджет на «дорогие» запасные проверки: полный перебор полей по всем
    // узлам — это десятки тысяч чтений, а тик идёт на главном runloop.
    // Ограничиваемся первыми 96 узлами — этого с запасом хватает.
    int fallbackBudget = 96;

    // Жёсткий бюджет по времени на весь обход: даже на слабом устройстве
    // поиск не должен занимать runloop дольше ~0.12 с. Не успели — выходим
    // с тем, что нашли, и повторим позже.
    const uint64_t kRootsBudgetUs = 120000ull;
    uint64_t rootsStartUs = ESPNowUs();
    BOOL outOfTime = NO;

    for (uint32_t i = 0; i < count1 && !outOfTime; i++) {
        if ((i & 0x0F) == 0 && ESPNowUs() - rootsStartUs >= kRootsBudgetUs) { outOfTime = YES; break; }
        uint64_t elem1 = ESPRead64(elements1 + i * 8);
        if (!ESPLikePointer(elem1)) { continue; }
        uint64_t z1 = ESPRead64(elem1 + 0x10);
        if (!ESPLikePointer(z1)) { continue; }
        uint64_t z2 = ESPRead64(z1 + 0x18);

        uint64_t elements2 = 0;
        uint32_t count2 = 0;
        if (!ESPReadArrayInfo(z2, &elements2, &count2)) { continue; }

        for (uint32_t j = 0; j < count2 && !outOfTime; j++) {
            if ((j & 0x0F) == 0 && ESPNowUs() - rootsStartUs >= kRootsBudgetUs) { outOfTime = YES; break; }
            uint64_t elem2 = ESPRead64(elements2 + j * 8);
            if (!ESPLikePointer(elem2)) { continue; }
            if (ESPRead8(elem2 + 0x20) != 0) { continue; }   // ровно один байт
            uint64_t z3 = ESPRead64(elem2 + 0x10);

            uint64_t elements3 = 0;
            uint32_t count3 = 0;
            if (!ESPReadArrayInfo(z3, &elements3, &count3)) { continue; }

            for (uint32_t k = 0; k < count3 && !outOfTime; k++) {
                if ((k & 0x3F) == 0 && ESPNowUs() - rootsStartUs >= kRootsBudgetUs) { outOfTime = YES; break; }
                uint64_t elem3 = ESPRead64(elements3 + k * 8);
                if (!ESPLikePointer(elem3)) { continue; }
                uint64_t klass = ESPRead64(elem3);   // без проверки — как в оригинале

                // 1) Точный путь оригинала: klass из таблицы кандидатов.
                if (!foundRoot && haveTags) {
                    for (int c = 0; c < 10; c++) {
                        if (candidates[c] == 0 || klass != candidates[c]) { continue; }
                        uint64_t v = ESPRead64(elem3 + kCandidateFieldOff[c]);
                        if (!ESPLikePointer(v)) { continue; }
                        uint64_t w = ESPRead64(v);
                        if (w == r->P3 && ESPLikePointer(r->P3)) {
                            foundRoot = v;
                        } else if (w == r->P2 && ESPLikePointer(r->P2)) {
                            if (!fallbackRoot) { fallbackRoot = v; }
                        }
                    }
                }

                // 2) Таблица не совпала — сверяем класс по всем типовым полям.
                if (!foundRoot && haveTags && fallbackBudget > 0) {
                    fallbackBudget--;
                    for (int e = 0; e < kFieldSweepCount; e++) {
                        uint64_t v = ESPRead64(elem3 + kFieldSweep[e]);
                        if (!ESPLikePointer(v)) { continue; }
                        uint64_t w = ESPRead64(v);
                        if (w == r->P3 && ESPLikePointer(r->P3)) {
                            foundRoot = v;
                            break;
                        }
                        if (w == r->P2 && ESPLikePointer(r->P2) && !fallbackRoot) {
                            fallbackRoot = v;
                        }
                    }
                }

                // 3) Тегов нет вовсе — проверяем саму цепочку списка игроков:
                //    годится любой узел, у которого она даёт [1, 0x800] записей.
                if (!haveTags && fallbackBudget > 0) {
                    fallbackBudget--;
                    for (int flag = 0; flag < 2; flag++) {
                        if (validatedRoot[flag] != 0) { continue; }
                        for (int e = 0; e < kFieldSweepCount; e++) {
                            uint64_t v = ESPRead64(elem3 + kFieldSweep[e]);
                            if (!ESPLikePointer(v)) { continue; }
                            uint32_t chainCount = 0;
                            if (ESPListCountForRoot(v, flag, &chainCount)) {
                                validatedRoot[flag] = v;
                                break;
                            }
                        }
                    }
                }

                // Камера. Сначала — точный признак оригинала: a2=[elem3+0x20],
                // [a2]==P4; имя «loa» ставит камеру безусловно, «qst» — пропуск,
                // иначе только если камеры ещё нет. Запасной путь (по валидным
                // view/proj у ребёнка) применяется ТОЛЬКО если точный не дал
                // ничего — иначе он может подсунуть чужой объект.
                uint64_t a2 = ESPRead64(elem3 + 0x20);
                if (!ESPLikePointer(a2)) { continue; }

                if (ESPLikePointer(r->P4) && ESPRead64(a2) == r->P4) {
                    if (ESPClassNameIs(klass, "loa")) {
                        camExact = a2;                  // «loa» перезаписывает камеру
                    } else if (!ESPClassNameIs(klass, "qst")) {
                        if (!camExact) { camExact = a2; }
                    }
                } else if (!camExact && !camContent) {
                    uint64_t child = ESPRead64(a2 + 0x10);
                    if (ESPLikePointer(child)) {
                        float viewCheck[16], projCheck[16];
                        if (ESPRawViewProj(child, viewCheck, projCheck)) {
                            camContent = a2;
                        }
                    }
                }
            }
        }
    }

    uint64_t cam = camExact ? camExact : camContent;

    uint64_t root = foundRoot ? foundRoot : fallbackRoot;
    int rootFlagFromContent = -1;
    if (!ESPLikePointer(root) && !haveTags) {
        if (validatedRoot[0] != 0) { root = validatedRoot[0]; rootFlagFromContent = 0; }
        else if (validatedRoot[1] != 0) { root = validatedRoot[1]; rootFlagFromContent = 1; }
    }

    // Прямая камера Axiom приоритетнее: не даём старому скану затереть её
    // «контентной» камерой, найденной по устаревшим тегам.
    if (ESPLikePointer(cam) && cam != r->camHolder && !ESPLikePointer(directCamera)) {
        r->camHolder = cam;
        r->camObj = 0;
        r->matrixReady = 0;
    }

    if (!ESPLikePointer(root)) {
        if (r->lastFail == 0) { r->lastFail = outOfTime ? 6 : 4; }
        return;
    }
    if (root == r->rootA) { return; }

    if (rootFlagFromContent >= 0) {
        // Корень найден по содержимому: тег неизвестен, но цепочка проверена.
        r->rootFlag = (uint32_t)rootFlagFromContent;
    } else if (!ESPCheckRoot(root)) {
        r->lastFail = 5;
        return;
    }

    r->rootA = root;
    r->camObj = 0;
    r->matrixReady = 0;
}

#pragma mark - Резолвер: игроки

// check_27674: корень валиден по классу. На Remaster 1.0.0 класс мира —
// «yde» (флаг 0) или «bwt» (флаг 1); старые теги P3/P2 оставлены запасными.
static int ESPCheckRoot(uint64_t root)
{
    ESPResolver *r = &gResolver;
    if (!ESPLikePointer(root)) { return 0; }
    uint64_t klass = ESPRead64(root);
    if (ESPClassNameIs(klass, "yde")) { r->rootFlag = 0; return 1; }
    if (ESPClassNameIs(klass, "bwt")) { r->rootFlag = 1; return 1; }
    if (klass == r->P3 && ESPLikePointer(r->P3)) { r->rootFlag = 0; return 1; }
    if (klass == r->P2 && ESPLikePointer(r->P2)) { r->rootFlag = 1; return 1; }
    return 0;
}

// validate_275a4: цепочка списка игроков от корня:
//   owner = [root + (флаг ? 0x50 : 0x40)] → [owner+0x30] → [..+0x18] → [..+0x10];
//   годен, если не (countA ≤ countB и ((countA-1)|(countB-1)) ≥ 0x2000).
static int ESPValidateRoot(uint64_t root)
{
    ESPResolver *r = &gResolver;
    uint64_t t1 = ESPRead64(root + (r->rootFlag ? 0x50 : 0x40));
    if (!ESPLikePointer(t1)) { return 0; }
    uint64_t t2 = ESPRead64(t1 + 0x30);
    if (!ESPLikePointer(t2)) { return 0; }
    uint64_t t3 = ESPRead64(t2 + 0x18);
    if (!ESPLikePointer(t3)) { return 0; }
    uint64_t t4 = ESPRead64(t3 + 0x10);
    if (!ESPLikePointer(t4)) { return 0; }

    uint32_t countA = ESPRead32(t3 + 0x18);
    uint32_t countB = ESPRead32(t4 + 0x18);
    if (countA <= countB) {
        uint32_t merged = (countA - 1u) | (countB - 1u);
        if (merged >= 0x2000u) { return 0; }
    }
    return 1;
}

// Ежетиковая проверка кэшированного корня (f_update): check_27674 + validate_275a4.
static int ESPRootStillValid(void)
{
    if (!ESPLikePointer(gResolver.rootA)) { return 0; }
    if (!ESPCheckRoot(gResolver.rootA)) { return 0; }
    return ESPValidateRoot(gResolver.rootA);
}

// Список игроков (порт f_27ed0): owner = [rootA + (флаг ? 0x50 : 0x40)];
// t2 = [owner+0x30]; t3 = [t2+0x18]; array = [t3+0x10];
// count = u32@(t3+0x18) ∈ [1,0x800]; элементы — array+0x20.
//
// ВАЖНО: Axiom берёт элемент массива как САМ объект актора (один разыменование
// от слота массива), а не [элемент]. Старый двойной разыменовывал класс и
// из-за этого не находил ни одного игрока. Оставляем адаптивный вариант: если
// по элементу класс не «jug»/«chh», пробуем [элемент] — так работают и сборки
// с обёрткой. Здоровье больше не отбрасывает игроков: при неверном смещении
// фильтр молча скрывал бы весь список.
static int ESPBuildPlayerList(uint64_t *outObjects, int capacity)
{
    ESPResolver *r = &gResolver;
    if (!ESPLikePointer(r->rootA)) { return -1; }

    uint64_t owner = ESPRead64(r->rootA + (r->rootFlag ? 0x50 : 0x40));
    if (!ESPLikePointer(owner)) { return -2; }
    uint64_t t2 = ESPRead64(owner + 0x30);
    if (!ESPLikePointer(t2)) { return -2; }
    uint64_t t3 = ESPRead64(t2 + 0x18);
    if (!ESPLikePointer(t3)) { return -2; }
    uint64_t items = ESPRead64(t3 + 0x10);
    if (!ESPLikePointer(items)) { return -3; }
    uint32_t count = ESPRead32(t3 + 0x18);
    if (count < 1 || count > 0x800) { return -3; }

    r->listVariant = 1;
    r->nEntries = count;

    int outCount = 0;
    uint32_t rejected = 0;
    uint64_t seen[64];
    int seenCount = 0;
    uint64_t firstRaw = 0;
    uint64_t firstActor = 0;

    for (uint32_t i = 0; i < count; i++) {
        uint64_t raw = ESPRead64(items + 0x20 + (uint64_t)i * 8);
        if (!ESPLikePointer(raw)) { rejected++; continue; }
        if (firstRaw == 0) { firstRaw = raw; }

        // Axiom: actor = element (single deref). Fallback: wrapped actor.
        // В режиме PASTAWARE имена классов другие — фильтр по «jug»/«chh»
        // молча выкинул бы всех игроков.
        uint64_t obj = raw;
        BOOL actorClass = r->pwMode ? YES :
            (ESPClassNameIs(ESPRead64(obj), "jug") ||
             ESPClassNameIs(ESPRead64(obj), "chh"));
        if (!actorClass) {
            uint64_t alt = ESPRead64(raw);
            if (ESPLikePointer(alt) &&
                (ESPClassNameIs(ESPRead64(alt), "jug") ||
                 ESPClassNameIs(ESPRead64(alt), "chh"))) {
                obj = alt;
                actorClass = YES;
            }
        }
        if (!actorClass) { rejected++; continue; }
        if (firstActor == 0) { firstActor = obj; }

        // Свой объект (если статик P1 жив) — не рисуем.
        if (!r->pwMode && ESPLikePointer(r->P1) && (obj == r->P1 || raw == r->P1)) {
            rejected++;
            continue;
        }

        int duplicate = 0;
        for (int s = 0; s < seenCount; s++) {
            if (seen[s] == obj) { duplicate = 1; break; }
        }
        if (duplicate) { continue; }
        if (seenCount < 64) { seen[seenCount++] = obj; }

        outObjects[outCount++] = obj;
        if (outCount >= capacity || outCount >= 64) { break; }
    }

    r->nRejected = rejected;

    char rawClass[48] = {0};
    char at10Class[48] = {0};
    uint64_t at10 = 0;
    if (firstRaw != 0) {
        ESPClassNameCopy(firstRaw, rawClass, sizeof(rawClass));
        at10 = ESPRead64(firstRaw + 0x10);
        ESPClassNameCopy(at10, at10Class, sizeof(at10Class));
    }

    if (outCount == 0 && count > 0) {
        static uint64_t sLastListLogUs = 0;
        uint64_t logNow = ESPNowUs();
        if (sLastListLogUs == 0 || logNow - sLastListLogUs >= 3000000ull) {
            sLastListLogUs = logNow;
            AscentHUDLog(@"[esp] список пуст: entries=%u reject=%u root=0x%llx flag=%d firstRaw=0x%llx rawClass=%s at10=0x%llx at10Class=%s firstActor=0x%llx",
                         count, rejected, r->rootA, r->rootFlag, firstRaw,
                         rawClass, at10, at10Class, firstActor);
        }
    } else if (outCount > 0) {
        static int sLoggedList = 0;
        if (!sLoggedList) {
            sLoggedList = 1;
            char actorClass[48] = {0};
            ESPClassNameCopy(outObjects[0], actorClass, sizeof(actorClass));
            AscentHUDLog(@"[esp] список: entries=%u actors=%d first=0x%llx class=%s",
                         count, outCount, outObjects[0], actorClass);
        }
    }
    return outCount;
}

// Одноразовый дамп памяти для разбора раскладки на устройстве. Пишем мир,
// цепочку списка и первые четыре актора с их компонентами. По этому файлу
// можно точно определить позицию/здоровье/команду без decrypted IPA.
static void ESPDumpAppendMemory(NSMutableData *data, uint64_t address, NSUInteger length)
{
    uint8_t buffer[0x400];
    if (length > sizeof(buffer)) { length = sizeof(buffer); }
    memset(buffer, 0, length);
    if (ESPLikePointer(address)) { ESPReadBulk(address, buffer, length); }
    [data appendBytes:buffer length:length];
}

static void ESPDumpAppendU64(NSMutableData *data, uint64_t value)
{
    [data appendBytes:&value length:sizeof(value)];
}

static void ESPDumpAppendClassName(NSMutableData *data, uint64_t object)
{
    char name[48];
    memset(name, 0, sizeof(name));
    uint64_t klass = ESPRead64(object);
    uint64_t namePtr = ESPLikePointer(klass) ? ESPRead64(klass + 0x10) : 0;
    if (ESPLikePointer(namePtr)) { ESPReadBulk(namePtr, name, sizeof(name) - 1); }
    [data appendBytes:name length:sizeof(name)];
}

// Список List<T>: сам объект, T[] и первые элементы. Нужен, чтобы на
// устройстве увидеть бокс-лист актора (actor+0x10 / +0x60) и компоненты.
static void ESPDumpAppendList(NSMutableData *data, uint64_t list)
{
    ESPDumpAppendU64(data, list);
    ESPDumpAppendClassName(data, list);
    ESPDumpAppendMemory(data, list, 0x100);
    uint64_t array = ESPRead64(list + 0x10);
    uint32_t count = ESPRead32(list + 0x18);
    ESPDumpAppendU64(data, array);
    ESPDumpAppendU64(data, (uint64_t)count);
    ESPDumpAppendMemory(data, array, 0x100);
    uint32_t stored = (count > 4) ? 4 : count;
    for (uint32_t i = 0; i < stored; i++) {
        uint64_t element = ESPRead64(array + 0x20 + (uint64_t)i * 8);
        ESPDumpAppendU64(data, element);
        ESPDumpAppendClassName(data, element);
        ESPDumpAppendMemory(data, element, 0x100);
    }
}

static void ESPWriteDiagnosticDump(uint64_t *objects, int count)
{
    static int sDumped = 0;
    if (sDumped) { return; }
    ESPResolver *r = &gResolver;
    if (!ESPLikePointer(r->rootA) || !r->matrixReady) { return; }

    NSMutableData *data = [NSMutableData data];
    const char magic[8] = { 'A', 'S', 'P', 'D', 'U', 'M', 'P', '2' };
    [data appendBytes:magic length:sizeof(magic)];
    ESPDumpAppendU64(data, r->base);
    ESPDumpAppendU64(data, r->rootA);
    ESPDumpAppendU64(data, (uint64_t)r->rootFlag);
    ESPDumpAppendU64(data, r->camHolder);
    ESPDumpAppendU64(data, (uint64_t)r->matrixReady);
    [data appendBytes:r->matrix length:64];
    uint64_t camChild = ESPRead64(r->camHolder + kOffCamChild);
    ESPDumpAppendU64(data, camChild);
    uint8_t rawMatrices[128];
    memset(rawMatrices, 0, sizeof(rawMatrices));
    if (ESPLikePointer(camChild)) {
        ESPReadBulk(camChild + kOffCamView, rawMatrices, sizeof(rawMatrices));
    }
    [data appendBytes:rawMatrices length:sizeof(rawMatrices)];

    // Мир и цепочка списка.
    ESPDumpAppendMemory(data, r->rootA, 0x200);
    uint64_t owner = ESPRead64(r->rootA + (r->rootFlag ? 0x50 : 0x40));
    uint64_t t2 = ESPRead64(owner + 0x30);
    uint64_t t3 = ESPRead64(t2 + 0x18);
    uint64_t array = ESPRead64(t3 + 0x10);
    ESPDumpAppendU64(data, owner);    ESPDumpAppendMemory(data, owner, 0x100);
    ESPDumpAppendU64(data, t2);       ESPDumpAppendMemory(data, t2, 0x100);
    ESPDumpAppendU64(data, t3);       ESPDumpAppendMemory(data, t3, 0x100);
    ESPDumpAppendU64(data, array);    ESPDumpAppendMemory(data, array, 0x100);

    uint32_t stored = (count > 4) ? 4 : (uint32_t)count;
    ESPDumpAppendU64(data, (uint64_t)stored);
    for (uint32_t i = 0; i < stored; i++) {
        uint64_t actor = objects[i];
        ESPDumpAppendU64(data, actor);
        ESPDumpAppendClassName(data, actor);
        ESPDumpAppendMemory(data, actor, 0x400);

        // Бокс-лист/позиция: entity=[actor+0x10], альтернативы +0x60/+0x70.
        ESPDumpAppendList(data, ESPRead64(actor + 0x10));
        ESPDumpAppendList(data, ESPRead64(actor + 0x60));
        ESPDumpAppendList(data, ESPRead64(actor + 0x70));

        uint64_t compHolder = ESPRead64(actor + kOffComponents);
        ESPDumpAppendU64(data, compHolder);
        ESPDumpAppendMemory(data, compHolder, 0x200);
        uint64_t compArray = ESPRead64(compHolder + 0x10);
        uint32_t compCount = ESPRead32(compHolder + 0x18);
        ESPDumpAppendU64(data, compArray);
        ESPDumpAppendU64(data, (uint64_t)compCount);
        ESPDumpAppendMemory(data, compArray, 0x100);

        uint32_t dumpComps = (compCount > 4) ? 4 : compCount;
        for (uint32_t c = 0; c < dumpComps; c++) {
            uint64_t comp = ESPRead64(compArray + 0x20 + (uint64_t)c * 8);
            ESPDumpAppendU64(data, comp);
            ESPDumpAppendClassName(data, comp);
            ESPDumpAppendMemory(data, comp, 0x100);
            // Axiom: comp+0x28 — контейнер «mqy» (кости/точки).
            ESPDumpAppendList(data, ESPRead64(comp + 0x28));
            ESPDumpAppendList(data, ESPRead64(comp + 0x30));
        }
    }

    NSString *path = [AscentStateDirectory() stringByAppendingPathComponent:@"esp-dump.bin"];
    NSError *error = nil;
    if ([data writeToFile:path options:NSDataWritingAtomic error:&error]) {
        // Копия в общий кэш: её проще забрать через Filza/TrollStore.
        [data writeToFile:@"/var/mobile/Library/Caches/ascent-esp-dump.bin"
                  options:NSDataWritingAtomic error:NULL];
        AscentHUDLog(@"[esp] дамп памяти: %@ (%lu байт)", path, (unsigned long)data.length);
        sDumped = 1;
    } else {
        AscentHUDLog(@"[esp] дамп не записан: %@", error.localizedDescription);
    }
}

// Моя команда: u8@(u64@(u64@(rootA+0xC0)+0xB0)+0x13) — только для корня P3
// (флаг 0). При корне P2 фильтр команды выключен (selfTeam = 0).
static uint32_t ESPMyTeam(void)
{
    if (gResolver.rootFlag != 0) { return 0; }
    uint64_t a = ESPRead64(gResolver.rootA + 0xC0);
    if (!ESPLikePointer(a)) { return 0; }
    uint64_t b = ESPRead64(a + 0xB0);
    if (!ESPLikePointer(b)) { return 0; }
    return ESPRead8(b + 0x13);
}

#pragma mark - Резолвер: позиция трансформа

// Валидации TRS-записи (48 байт: позиция, кватернион, масштаб) — как в оригинале.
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

// Проверка позиции (f_2b7cc): не (0,0,0), всё конечно, max(|x|,|y|,|z|) ≤ 20000.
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

// Позиция мира из Transform (порт get_position_by_transform_with):
//   P = [transform+0x10]; arr = [P+0x28]; index = u32@(P+0x30);
//   nodes = [arr+0x18] (TRS-записи по 48 байт), parents = [arr+0x20] (индексы);
//   acc = своя позиция; далее ≤50 раз: acc = parent.pos + parent.quat ×
//   (parent.scale ⊙ acc); индекс < 0 — стоп.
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

// Компоненты игрока. Axiom (FUN_100025624): a = [obj+0x28] — держатель
// «nwb»; array = [a+0x10] — T[]; count = u32@(a+0x18); элементы — array+0x20.
// Старый вариант (PastaWare) читал ещё один хоп: b=[a+0x10] (List),
// elements=[b+0x10], count=u32@(b+0x18). Пробуем оба, сначала Axiom.
static int ESPComponentElements(uint64_t obj, uint64_t *outElements, uint32_t *outCount)
{
    uint64_t a = ESPRead64(obj + kOffComponents);
    if (!ESPLikePointer(a)) { return 0; }

    // Axiom: a+0x10 — уже массив, a+0x18 — количество.
    uint64_t array = ESPRead64(a + 0x10);
    uint32_t count = ESPRead32(a + 0x18);
    if (ESPLikePointer(array) && count >= 1 && count <= kMaxComponents) {
        uint64_t first = ESPRead64(array + 0x20);
        if (ESPLikePointer(first)) {
            *outElements = array;
            *outCount = count;
            return 1;
        }
    }

    // PastaWare legacy: a+0x10 — List<T>, b+0x10 — T[], b+0x18 — count.
    uint64_t b = array;
    if (!ESPLikePointer(b)) { return 0; }
    uint64_t legacyArray = ESPRead64(b + 0x10);
    uint32_t legacyCount = ESPRead32(b + 0x18);
    if (ESPLikePointer(legacyArray) && legacyCount >= 1 && legacyCount <= kMaxComponents) {
        uint64_t first = ESPRead64(legacyArray + 0x20);
        if (ESPLikePointer(first)) {
            *outElements = legacyArray;
            *outCount = legacyCount;
            return 1;
        }
    }
    return 0;
}

// Позиция по компоненту (f_2b6f8): трансформ по [comp+0x28], иначе по [comp+0x30].
static int ESPPositionFromComponent(uint64_t comp, float out[3])
{
    uint64_t t = ESPRead64(comp + 0x28);
    if (t >= 0x1000001ull && ESPPositionFromTransform(t, out) && ESPPosValid(out)) { return 1; }
    t = ESPRead64(comp + 0x30);
    if (t >= 0x1000001ull && ESPPositionFromTransform(t, out) && ESPPosValid(out)) { return 1; }
    return 0;
}

// Бокс-лист актора. У «chh» Axiom хранит List`1 по +0x10; элементы —
// «vaa»/«kpe». У «kpe» корень/трансформ читается по +0x30 и +0x78.
static int ESPPositionFromEntityList(uint64_t obj, float out[3])
{
    uint64_t list = ESPRead64(obj + 0x10);
    if (!ESPLikePointer(list)) { return 0; }
    if (!ESPClassNameIs(ESPRead64(list), "List`1")) { return 0; }
    uint64_t array = ESPRead64(list + 0x10);
    uint32_t count = ESPRead32(list + 0x18);
    if (!ESPLikePointer(array) || count < 1 || count > 0x200) { return 0; }

    uint32_t limit = (count > 8) ? 8 : count;
    for (uint32_t i = 0; i < limit; i++) {
        uint64_t element = ESPRead64(array + 0x20 + (uint64_t)i * 8);
        if (!ESPLikePointer(element)) { continue; }

        uint64_t t = ESPRead64(element + 0x30);
        if (ESPLikePointer(t)) {
            uint64_t tt = ESPRead64(t + 0x10);
            if (ESPLikePointer(tt) &&
                ESPPositionFromTransform(tt, out) && ESPPosValid(out)) { return 1; }
            if (ESPPositionFromTransform(t, out) && ESPPosValid(out)) { return 1; }
        }
        uint64_t g = ESPRead64(element + 0x78);
        if (ESPLikePointer(g)) {
            uint64_t gt = ESPRead64(g + 0x10);
            if (ESPLikePointer(gt) &&
                ESPPositionFromTransform(gt, out) && ESPPosValid(out)) { return 1; }
            if (ESPPositionFromTransform(g, out) && ESPPosValid(out)) { return 1; }
        }
        uint64_t e = ESPRead64(element + 0x10);
        if (ESPLikePointer(e) &&
            ESPPositionFromTransform(e, out) && ESPPosValid(out)) { return 1; }
        if (ESPPositionFromTransform(element, out) && ESPPosValid(out)) { return 1; }
    }
    return 0;
}

// Позиция игрока. Сначала пробуем прямые держатели трансформа, которые
// использовал PastaWare/Axiom:
//   [obj+0x70] → [+0x10] → transform;  [obj+0x60] → [+0x10] → transform.
// Затем — бокс-лист [obj+0x10] и компоненты [obj+0x28].
static int ESPPositionForPlayer(uint64_t obj, float out[3])
{
    // 0) PASTAWARE: трансформ игрока лежит по [obj+0x28]. Класс элемента
    //    сверяется со статиками [base+0xB6AE960]/[base+0xB6AE9D8].
    if (gResolver.pwMode) {
        uint64_t transform = ESPRead64(obj + 0x28);
        if (ESPLikePointer(transform) &&
            ESPPositionFromTransform(transform, out) && ESPPosValid(out)) { return 1; }
        // Если статик-класс прочитать не удалось, всё равно пробуем тот же
        // офсет: валидация позиции отбросит случайные указатели.
    }

    // 1) Держатель трансформа [obj+0x70] (f_2840c PastaWare).
    uint64_t holder = ESPRead64(obj + kOffPlayerHolder);
    if (ESPLikePointer(holder)) {
        uint64_t transform = ESPRead64(holder + 0x10);
        if (ESPLikePointer(transform) &&
            ESPPositionFromTransform(transform, out) && ESPPosValid(out)) { return 1; }
        if (ESPPositionFromTransform(holder, out) && ESPPosValid(out)) { return 1; }
    }

    // 2) Axiom для «chh»: [obj+0x60] — объект с трансформом/позицией.
    uint64_t alt = ESPRead64(obj + 0x60);
    if (ESPLikePointer(alt)) {
        uint64_t transform = ESPRead64(alt + 0x10);
        if (ESPLikePointer(transform) &&
            ESPPositionFromTransform(transform, out) && ESPPosValid(out)) { return 1; }
        if (ESPPositionFromTransform(alt, out) && ESPPosValid(out)) { return 1; }
    }

    // 3) Бокс-лист [obj+0x10].
    if (ESPPositionFromEntityList(obj, out) && ESPPosValid(out)) { return 1; }

    // 4) Компоненты игрока.
    uint64_t elements = 0;
    uint32_t count = 0;
    if (!ESPComponentElements(obj, &elements, &count)) { return 0; }

    // 3a) Axiom: компоненты класса «vxc» с ненулевым байтом +0x13.
    for (uint32_t i = 0; i < count; i++) {
        uint64_t comp = ESPRead64(elements + 0x20 + (uint64_t)i * 8);
        if (!ESPLikePointer(comp)) { continue; }
        if (!ESPClassNameIs(ESPRead64(comp), "vxc")) { continue; }
        if (ESPRead8(comp + 0x13) == 0) { continue; }
        if (ESPPositionFromComponent(comp, out) && ESPPosValid(out)) { return 1; }
    }

    // 3b) Старый путь: компонент класса K1 → [comp+0x28].
    if (ESPLikePointer(gResolver.K1)) {
        for (uint32_t i = 0; i < count; i++) {
            uint64_t comp = ESPRead64(elements + 0x20 + (uint64_t)i * 8);
            if (!ESPLikePointer(comp)) { continue; }
            if (ESPRead64(comp) != gResolver.K1) { continue; }
            uint64_t t = ESPRead64(comp + 0x28);
            if (!ESPLikePointer(t)) { continue; }
            if (ESPPositionFromTransform(t, out) && ESPPosValid(out)) { return 1; }
        }
    }

    // 3c) Любой компонент через f_2b6f8.
    for (uint32_t i = 0; i < count; i++) {
        uint64_t comp = ESPRead64(elements + 0x20 + (uint64_t)i * 8);
        if (!ESPLikePointer(comp)) { continue; }
        if (ESPPositionFromComponent(comp, out)) { return 1; }
    }
    return 0;
}

#pragma mark - Резолвер: проекция

// Мир→экран по 4x4 матрице (column-major: элемент (row r, col c) = m[c*4+r]).
// Результат нормализован (0..1); невидимо за спиной камеры (w < 1e-4).
// w проекции — это расстояние вдоль взгляда камеры в метрах (1 юнит Unity
// = 1 м): отдаём его через outDepth, если он нужен (NULL — не нужен).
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
    // Переключатель читаем с диска не чаще 4 раз в секунду: тик теперь идёт
    // на главном runloop, а разбор plist 15 раз в секунду давал бы лишние
    // подвисания меню.
    static double sCachedEspSwitch = 0.0;
    static uint64_t sCachedSwitchUs = 0;
    uint64_t tickNow = ESPNowUs();
    double espSwitch;
    if (sCachedSwitchUs != 0 && tickNow - sCachedSwitchUs < 250000ull) {
        espSwitch = sCachedEspSwitch;
    } else {
        espSwitch = AscentSharedNumber(@"cheat.esp");
        sCachedEspSwitch = espSwitch;
        sCachedSwitchUs = tickNow;
    }

    // Диагностика в журнал: видно и тумблер, и доступ, и каталог состояния.
    // Пишем на первом проходе и дальше не чаще раза в 2 с.
    {
        static uint64_t sLastDiagUs = 0;
        uint64_t diagNow = ESPNowUs();
        if (sLastDiagUs == 0 || diagNow - sLastDiagUs >= 2000000ull) {
            sLastDiagUs = diagNow;
            AscentHUDLog(@"[esp] тик: cheat.esp=%.1f, attached=%d, base=0x%llx, каталог=%s",
                         espSwitch, AscentGameIsAttached(), gResolver.base,
                         AscentStateDirectory().UTF8String);
        }
    }

    if (espSwitch <= 0.5) {
        // Выключено: сбрасываем резолвер, чтобы при включении всё перечиталось.
        uint64_t keptBase = gResolver.base;
        memset(&gResolver, 0, sizeof(gResolver));
        gResolver.base = keptBase;
        AscentESPPublish(NULL, 0, NO, "esp выключен");
        return;
    }
    if (!AscentGameIsAttached()) {
        // ESP включён, а доступа к игре нет — берём его САМИ, не полагаясь на
        // таймер HUDApp: иначе при неработающем таймере переключатели вообще
        // не доезжали до чтения памяти, и в журнале не было ни одной строки
        // «[esp]». Повторяем не чаще раза в 3 с, чтобы не долбить task_for_pid.
        static uint64_t sLastAttachUs = 0;
        static int sAttaching = 0;
        uint64_t attachNow = ESPNowUs();
        // Привязку делаем в ФОНЕ: теперь в ней есть перебор всех задач ядра,
        // а он занимает десятки миллисекунд — на главном runloop это
        // подвесило бы меню и сам цикл ESP.
        if ((sLastAttachUs == 0 || attachNow - sLastAttachUs >= 3000000ull) &&
            __sync_bool_compare_and_swap(&sAttaching, 0, 1)) {
            sLastAttachUs = attachNow;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    AscentGameProbe(@"standoff");
                }
                __sync_lock_release(&sAttaching);
            });
        }
        if (!AscentGameIsAttached()) {
            AscentESPPublish(NULL, 0, NO, "нет доступа к процессу игры");
            return;
        }
    }

    ESPResolver *r = &gResolver;
    uint64_t now = ESPNowUs();

    if (r->base == 0) {
        r->base = AscentGameImageBase(@"UnityFramework");
        if (r->base == 0) {
            AscentESPPublish(NULL, 0, NO, "образ UnityFramework не найден");
            return;
        }
    }

    // 1) Статики: P1..P4, K1.
    if (r->lastScanUs == 0 || now - r->lastScanUs >= kScanIntervalUs) {
        r->lastScanUs = now;
        ESPScanStatics(r->base);
    }

    // 2) Корень и камера. Каждый тик кэшированный корень перепроверяется
    // (f_update: check_27674 + validate_275a4); при провале — полный поиск.
    if (!r->pwMode && ESPLikePointer(r->rootA) && !ESPRootStillValid()) {
        r->rootA = 0;
        r->camObj = 0;
        r->matrixReady = 0;
    }
    BOOL needRoots = (r->lastRootsUs == 0 || now - r->lastRootsUs >= kRootsIntervalUs ||
                      ((!ESPLikePointer(r->rootA) || !r->matrixReady) &&
                       now - r->lastRootsUs >= kRootsRetryUs));
    if (needRoots) {
        r->lastRootsUs = now;
        ESPFindRoots();
    }

    // 3) Матрица камеры.
    if (!ESPUpdateMatrix()) {
        char status[256];
        snprintf(status, sizeof(status),
                 "ESP: нет матрицы | fail=%d base=0x%llx root=0x%llx cam=0x%llx",
                 r->lastFail, r->base, r->rootA, r->camHolder);
        AscentESPPublish(NULL, 0, NO, status);
        return;
    }

    // 4) Список игроков.
    uint64_t objects[kAscentESPMaxPlayers];
    int count = ESPBuildPlayerList(objects, kAscentESPMaxPlayers);
    if (count < 0) {
        const char *why = "нет данных";
        if (count == -1) { why = "нет корня"; }
        else if (count == -2) { why = "корень без списка"; }
        else if (count == -3) { why = "структура списка не найдена"; }
        char status[256];
        snprintf(status, sizeof(status), "ESP: %s | fail=%d flag=%d root=0x%llx cam=0x%llx",
                 why, r->lastFail, r->rootFlag, r->rootA, r->camHolder);
        AscentESPPublish(NULL, 0, NO, status);
        return;
    }

    // Одноразовый дамп: акторы и их память для точного разбора полей.
    ESPWriteDiagnosticDump(objects, count);

    // 5) Позиции и проекция.
    AscentESPPlayer players[kAscentESPMaxPlayers];
    memset(players, 0, sizeof(players));
    int playerCount = 0;
    uint32_t myTeam = ESPMyTeam();

    for (int i = 0; i < count && playerCount < kAscentESPMaxPlayers; i++) {
        uint64_t obj = objects[i];

        float pos[3];
        if (!ESPPositionForPlayer(obj, pos)) { continue; }

        uint32_t health = ESPRead8(obj + kOffHealth);

        static int sLoggedFirstPlayer = 0;
        if (!sLoggedFirstPlayer) {
            sLoggedFirstPlayer = 1;
            AscentHUDLog(@"[esp] первый игрок: obj=0x%llx pos=%.2f,%.2f,%.2f health=%u",
                         obj, pos[0], pos[1], pos[2], health);
        }

        CGPoint feet;
        CGPoint headPoint;
        float depth = 0.0f;
        float headPos[3] = {pos[0], pos[1] + 1.75f, pos[2]};
        if (!ESPWorldToScreen(r->matrix, pos, &feet, &depth)) { continue; }
        if (!ESPWorldToScreen(r->matrix, headPos, &headPoint, NULL)) { continue; }

        float boxHeight = fabsf(feet.y - headPoint.y);
        if (boxHeight < 0.004f) { continue; }

        AscentESPPlayer *player = &players[playerCount];
        player->screen = CGPointMake((feet.x + headPoint.x) * 0.5f,
                                     (feet.y + headPoint.y) * 0.5f);
        player->boxHeight = boxHeight;
        player->health = (float)health * (100.0f / 32.0f);
        if (player->health > 100.0f) { player->health = 100.0f; }
        // Команда пока не фильтруется: снимок всегда рисуем как врагов.
        // Фильтр «своих» в оригинале идёт по отдельному источнику myTeam,
        // и ошибка в нём молча скрывала бы всех игроков.
        player->team = 1;
        // Расстояние: w матрицы проекции = глубина вдоль взгляда камеры
        // (в метрах). Для подписи «N m» под боксом точности хватает.
        player->distance = (int)(depth + 0.5f);
        player->name[0] = 0;
        playerCount++;
    }

    r->nPlayers = (uint32_t)playerCount;

    if (count > 0 && playerCount == 0) {
        static uint64_t sLastPosFailUs = 0;
        if (sLastPosFailUs == 0 || now - sLastPosFailUs >= 3000000ull) {
            sLastPosFailUs = now;
            AscentHUDLog(@"[esp] акторы=%d, но позиция не найдена (первый 0x%llx)",
                         count, objects[0]);
        }
    }

    char status[256];
    const char *matrixName = "P×V";
    if (r->matrixSource == 1) { matrixName = "быстрая"; }
    else if (r->matrixSource == 3) { matrixName = "PW cache"; }
    else if (r->matrixSource == 4) { matrixName = "PW VP"; }
    snprintf(status, sizeof(status),
             "ESP: корень ok (флаг %d), матр %s, список v%d, игроков %d (записей %u, отбрано %u, моя команда %u)",
             r->rootFlag, matrixName,
             r->listVariant, playerCount, r->nEntries, r->nRejected, myTeam);
    AscentESPPublish(players, playerCount, YES, status);

    // Периодический подробный лог для отладки на устройстве.
    if (now - r->lastLogUs >= 5000000ull) {
        r->lastLogUs = now;
        AscentHUDLog(@"[esp] base=0x%llx P1=0x%llx P2=0x%llx P3=0x%llx K1=0x%llx",
                     r->base, r->P1, r->P2, r->P3, r->K1);
        AscentHUDLog(@"[esp] root=0x%llx флаг=%d камера=0x%llx матр=%d записей=%u отбрано=%u игроков=%d",
                     r->rootA, r->rootFlag, r->camHolder, r->matrixSource,
                     r->nEntries, r->nRejected, playerCount);
    }
}

#pragma mark - Таймер

static dispatch_queue_t gESPTickQueue = NULL;
static int gESPTickBusy = 0;

static void AscentESPStartTimer(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Цикл ESP крутится на ГЛАВНОМ runloop — тем же механизмом, что и
        // таймер строки статуса в меню, который на устройстве работает
        // заведомо. Отдельный dispatch-источник мог вообще не запуститься
        // (тогда счётчик кадров навсегда оставался нулём), а NSTimer на
        // главном runloop гарантированно тикает, пока жив оверлей.
        //
        // Само чтение памяти уводим в отдельную последовательную очередь:
        // обход указателей игры — это десятки тысяч обращений к mach, и на
        // главном потоке он подвешивал оверлей (переставали нажиматься тапы).
        gESPTickQueue = dispatch_queue_create("com.ascentios.esp.tick", DISPATCH_QUEUE_SERIAL);
        dispatch_async(dispatch_get_main_queue(), ^{
            AscentHUDLog(@"[esp] цикл запущен (runloop 66 мс, чтение в фоне)");
            NSTimer *timer = [NSTimer timerWithTimeInterval:0.066
                                                    repeats:YES
                                                      block:^(NSTimer *fireTimer) {
                // Пропускаем кадр, если прошлый проход ещё не закончился.
                if (!__sync_bool_compare_and_swap(&gESPTickBusy, 0, 1)) { return; }
                dispatch_async(gESPTickQueue, ^{
                    @autoreleasepool {
                        AscentESPTickOnce();
                    }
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

// AscentGameTick (GameMemory.mm, таймер HUDApp) зовёт эту пару, чтобы ESP
// читал память только когда есть и тумблер, и task-порт. Само чтение тик
// включает/выключает по ключу cheat.esp из общего файла, поэтому здесь
// достаточно поднять цикл; останавливать его не нужно — без переключателя
// тик публикует «esp выключен» и сбрасывает резолвер.
void AscentESPSetEnabled(BOOL enabled)
{
    if (enabled) {
        AscentESPStartTimer();
    }
}

BOOL AscentESPIsEnabled(void)
{
    return AscentSharedNumber(@"cheat.esp") > 0.5;
}

void AscentESPRunProbe(void)
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            uint64_t base = gResolver.base ? gResolver.base : AscentGameImageBase(@"UnityFramework");
            AscentHUDLog(@"[esp] probe: attached=%d base=0x%llx UnityFramework=%d",
                         AscentGameIsAttached(), base, base != 0);
            if (base == 0 || !AscentGameIsAttached()) {
                AscentHUDLog(@"[esp] probe: нет данных для проверки");
                return;
            }
            ESPResolver saved = gResolver;
            gResolver.base = base;
            ESPScanStatics(base);
            AscentHUDLog(@"[esp] probe: P1=0x%llx P2=0x%llx P3=0x%llx P4=0x%llx K1=0x%llx",
                         gResolver.P1, gResolver.P2, gResolver.P3, gResolver.P4, gResolver.K1);
            uint64_t savedRootA = gResolver.rootA;
            int savedFlag = gResolver.rootFlag;
            ESPFindRoots();
            AscentHUDLog(@"[esp] probe: корень=0x%llx флаг=%d fail=%d камера=0x%llx",
                         gResolver.rootA, gResolver.rootFlag, gResolver.lastFail, gResolver.camHolder);
            if (ESPLikePointer(gResolver.rootA) && ESPUpdateMatrix()) {
                uint64_t objects[kAscentESPMaxPlayers];
                int count = ESPBuildPlayerList(objects, kAscentESPMaxPlayers);
                AscentHUDLog(@"[esp] probe: матр ok (src=%d), список: %d (v%d, записей %u, отбрано %u)",
                             gResolver.matrixSource, count, gResolver.listVariant,
                             gResolver.nEntries, gResolver.nRejected);
            } else {
                AscentHUDLog(@"[esp] probe: матрица/корень не подтвердились");
            }
            // Восстанавливаем состояние рабочего прохода (кроме времён —
            // таймер сам перечитает по своим интервалам).
            gResolver.P1 = saved.P1; gResolver.P2 = saved.P2;
            gResolver.P3 = saved.P3; gResolver.P4 = saved.P4;
            gResolver.K1 = saved.K1;
            gResolver.rootA = savedRootA;
            gResolver.rootFlag = savedFlag;
        }
    });
}
