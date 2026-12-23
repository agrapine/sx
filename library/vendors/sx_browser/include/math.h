#pragma once

static inline double fabs(double x) { return __builtin_fabs(x); }
static inline double sqrt(double x) { return __builtin_sqrt(x); }
static inline double floor(double x) { return __builtin_floor(x); }
static inline double ceil(double x) { return __builtin_ceil(x); }

double pow(double x, double y);
double fmod(double x, double y);
double cos(double x);
double acos(double x);
