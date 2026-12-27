cmake_minimum_required(VERSION 3.22)
project(cinestashnode CXX)

# Node.js for Android (from nodejs-mobile, MIT licence), downloaded into app/libnode by build.sh.
set(LIBNODE ${CMAKE_CURRENT_SOURCE_DIR}/../../../libnode)

add_library(node SHARED IMPORTED)
set_target_properties(node PROPERTIES IMPORTED_LOCATION ${LIBNODE}/bin/${ANDROID_ABI}/libnode.so)

add_library(nodestart SHARED node-start.cpp)
set_target_properties(nodestart PROPERTIES CXX_STANDARD 17)
target_include_directories(nodestart PRIVATE ${LIBNODE}/include/node)
find_library(log-lib log)
target_link_libraries(nodestart node ${log-lib})
