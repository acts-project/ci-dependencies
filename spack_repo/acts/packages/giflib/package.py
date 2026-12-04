# Copyright Spack Project Developers. See COPYRIGHT file for details.
#
# SPDX-License-Identifier: (Apache-2.0 OR MIT)

from spack.package import *
from spack_repo.builtin.packages.giflib.package import Giflib as GiflibBase


# Temporary until https://github.com/spack/spack-packages/pull/8110 lands.
class Giflib(GiflibBase):
    patch("darwin-6.1.3.patch", when="@6.1.3 platform=darwin")
