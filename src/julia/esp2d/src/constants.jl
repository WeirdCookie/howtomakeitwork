# Physical constants and reference values used throughout the model.
# All quantities are SI unless stated otherwise.

const ELEMENTARY_CHARGE = 1.602176634e-19       # C
const BOLTZMANN_CONSTANT = 1.380649e-23         # J/K
const VACUUM_PERMITTIVITY = 8.8541878128e-12    # F/m
const STANDARD_PRESSURE = 101325.0              # Pa
const STANDARD_TEMPERATURE = 293.15             # K (reference for Peek's delta)
const REFERENCE_TEMPERATURE = 273.15            # K (Sutherland reference)
const REFERENCE_VISCOSITY = 1.716e-5            # Pa s (air at 273.15 K)
const SUTHERLAND_CONSTANT = 110.4               # K
const AIR_GAS_CONSTANT = 287.05                 # J/(kg K)
const AIR_MOLAR_MASS = 0.0289647                # kg/mol
const AIR_ION_MASS = 1.66e-25                   # kg, ~100 u cluster ion
const CUNNINGHAM_MEAN_FREE_PATH = 66e-9         # m, air at 293 K / 101325 Pa
const ELECTRIC_FIELD_REFERENCE = 1.0e6          # V/m, for scaling
const KINEMATIC_VISCOSITY_AIR = 1.5e-5          # m^2/s, ~293 K

# Peek's law default coefficients.  The formula is applied with the wire
# radius in centimetres, which is the unit convention of the classical
# empirical constants:
#
#     E_peek = E0 * delta * (1 + K / sqrt(delta * r_cm)) / roughness
#
# E0 is on the order of 3 MV/m for air at standard conditions.  The model
# exposes these coefficients so that the user can match a particular corona
# polarity, pressure, humidity or electrode finish.
const PEEK_E0_DEFAULT = 3.0e6                    # V/m
const PEEK_K_DEFAULT = 0.0308                    # sqrt(cm)
const PEEK_DELTA_PRESSURE = 101325.0             # Pa
const PEEK_DELTA_TEMPERATURE = 293.15            # K

# Standard gravity (m/s^2)
const STANDARD_GRAVITY = 9.80665

# Numerical floors.  These are not physics; they only keep divisions finite.
const EPS = 1.0e-30
const MIN_DENSITY = 1.0e-30
