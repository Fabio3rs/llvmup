#include <iostream>
#include <stdexcept>
#include <vector>

extern "C" int twice(int);

int main() {
#ifdef __APPLE__
#ifndef _LIBCPP_VERSION
#error Expected libc++
#endif
#endif
    const std::vector<int> values{20, 1};
    try {
        (void)values.at(2);
    } catch (const std::out_of_range&) {
        const int result = twice(values[0] + values[1]);
        std::cout << result << '\n';
        return result == 42 ? 0 : 1;
    }
    return 2;
}
