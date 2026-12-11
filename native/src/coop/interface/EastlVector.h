// Hades Online - MIT License, Copyright (c) Hades Online contributors
//
// HadesOnline: the only EASTL piece the ported CoopMod code needs is read access
// to the engine's eastl::vector<T*, eastl::allocator_forge> members of
// sgg::PlayerManager. Instead of vendoring EASTL (upstream links
// EASTL-forge1.51), this is a layout-compatible view: EASTL's vector is
// { T* mpBegin; T* mpEnd; compressed_pair<T* mpCapacity, allocator> }, and
// allocator_forge is empty, so the object is exactly three pointers (0x18).
// We never grow or free these vectors; the engine owns them.
#pragma once

#include <cstddef>

namespace eastl {

template <typename T, typename Allocator = void> struct vector {
    T *mpBegin;
    T *mpEnd;
    T *mpCapacity;

    size_t size() const noexcept { return static_cast<size_t>(mpEnd - mpBegin); }
    T &operator[](size_t i) noexcept { return mpBegin[i]; }
    const T &operator[](size_t i) const noexcept { return mpBegin[i]; }
    T *begin() noexcept { return mpBegin; }
    T *end() noexcept { return mpEnd; }
    const T *begin() const noexcept { return mpBegin; }
    const T *end() const noexcept { return mpEnd; }
};

struct allocator_forge {};

static_assert(sizeof(vector<void *, allocator_forge>) == 0x18, "eastl::vector layout");

} // namespace eastl
